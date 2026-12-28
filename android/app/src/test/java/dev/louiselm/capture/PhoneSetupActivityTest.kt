package dev.louiselm.capture

import android.Manifest
import android.annotation.SuppressLint
import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.ClipData
import android.content.ClipboardManager
import android.graphics.Rect
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.os.Looper
import android.os.Parcel
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.ImageView
import android.widget.ScrollView
import android.widget.TextView
import androidx.work.Configuration
import androidx.work.WorkManager
import androidx.work.impl.WorkManagerImpl
import java.time.Duration
import java.util.concurrent.ExecutorService
import java.util.concurrent.FutureTask
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.controller.ActivityController
import org.robolectric.android.util.concurrent.PausedExecutorService
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowLog
import org.robolectric.shadows.ShadowToast
import org.robolectric.util.ReflectionHelpers

/** Observe the platform request. Robolectric has no system Recents surface. */
class SetupWindow : PhoneControlActivity() {
    var recentsEnabled = true

    override fun setRecentsScreenshotEnabled(enabled: Boolean) {
        recentsEnabled = enabled
        super.setRecentsScreenshotEnabled(enabled)
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en", shadows = [PhoneScreenClientFixture::class,
    PhoneScreenAuthenticatorFixture::class, PhoneScreenLocalKeyFixture::class,
    CameraFixture::class, UpdatePairingKey::class, SetupReceiverFixture::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneSetupActivityTest {
    private lateinit var controller: ActivityController<SetupWindow>
    private val activity get() = controller.get()
    private val worker = PausedExecutorService()
    private val main = shadowOf(Looper.getMainLooper())
    private val token = "FACEB00C".repeat(8)
    private val code = "0012 3456"
    private val spoken = "0 0 1 2 3 4 5 6"
    private val clipboard get() = activity.getSystemService(ClipboardManager::class.java)
    private val labels get() = activity.window.decorView.allViews.filterIsInstance<TextView>()

    @Before
    fun prepare() {
        PhoneScreenFixture.reset()
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions(Manifest.permission.CAMERA, "${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        controller = Robolectric.buildActivity(SetupWindow::class.java)
        for (name in listOf("networkExecutor", "removalExecutor", "captureExecutor")) {
            ReflectionHelpers.getField<ExecutorService>(activity, name).shutdown()
            ReflectionHelpers.setField(activity, name, worker)
        }
    }

    private fun start(status: PhoneControlStatus, openSetup: Boolean = true) {
        PhoneScreenFixture.status = status
        controller.setup()
        clipboard.setPrimaryClip(ClipData.newPlainText("fixture", "untouched"))
        repeat(4) { drain() }
        if (openSetup) click(R.string.home_setup)
    }

    private fun drain() {
        val tasks = FutureTask { worker.runAll() }
        Thread(tasks).start()
        tasks.get()
        main.idle()
    }

    @After
    fun close() {
        SetupReceiverFixture.failure = null
        SetupReceiverFixture.reply = "unknown_pairing"
        controller.close()
        worker.shutdownNow()
        main.idle()
        inspectOutputs()
    }

    private fun button(label: String) = labels.filterIsInstance<Button>().single { it.isShown && it.text.toString() == label }

    private fun click(id: Int) = button(activity.getString(id)).performClick()

    private fun clean(value: String) {
        val text = value.replace("\u0000", "")
        assertFalse(text.contains(token, ignoreCase = true) || code in text || spoken in text || "00123456" in text)
    }

    private fun inspectOutputs() {
        assertEquals("untouched", clipboard.primaryClip?.getItemAt(0)?.text)
        assertTrue(activity.getSystemService(NotificationManager::class.java).activeNotifications.isEmpty())
        clean(ShadowToast.getTextOfLatestToast().orEmpty())
        for (entry in ShadowLog.getLogs()) {
            clean(entry.tag + entry.msg + entry.throwable?.stackTraceToString())
        }
        clean(activity.intent.toUri(0))
        for (file in activity.dataDir.walkTopDown().filter { it.isFile }) {
            clean(file.readBytes().toString(Charsets.ISO_8859_1))
        }
    }

    private fun audit(comparing: Boolean = false) {
        assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
        assertNull((activity.authority.currentStatus as? PhoneControlStatus.Pending)?.value?.matchingCode)
        if (comparing) {
            val digits = labels.single { it.isShown && it.text == code }
            assertEquals(spoken, digits.contentDescription)
            assertFalse(digits.isTextSelectable)
            assertFalse(digits.isLongClickable)
        } else {
            for (label in labels) clean("${label.text} ${label.contentDescription}")
        }
        val state = Bundle()
        controller.saveInstanceState(state)
        assertTrue(state.containsKey("setup") && state.containsKey("access"))
        val parcel = Parcel.obtain()
        try {
            parcel.writeBundle(state)
            val bytes = parcel.marshall()
            clean(bytes.toString(Charsets.ISO_8859_1))
        } finally {
            parcel.recycle()
        }
        inspectOutputs()
    }

    @Test
    @Config(qualifiers = "en-rUS-w320dp-h568dp-port-xhdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun smallScannerFits() = shortScreen(1f)

    @Test
    @Config(qualifiers = "en-rUS-w320dp-h568dp-port-xhdpi")
    @GraphicsMode(GraphicsMode.Mode.NATIVE)
    fun largestTextSetupAndScannerFit() = shortScreen(2f)

    private fun shortScreen(scale: Float) {
        RuntimeEnvironment.setFontScale(scale)
        start(PhoneControlStatus.Unpaired, openSetup = false)
        val root = activity.findViewById<ViewGroup>(android.R.id.content).getChildAt(0) as ViewGroup
        root.getChildAt(0).pad(0, 30, 0, 18)
        fun layout() {
            root.measure(View.MeasureSpec.makeMeasureSpec(root.dp(320), View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(root.dp(568), View.MeasureSpec.EXACTLY))
            root.layout(0, 0, root.measuredWidth, root.measuredHeight)
        }
        fun checkAction(id: Int): Button {
            val label = activity.getString(id)
            val button = labels.filterIsInstance<Button>().single { it.isShown && it.text == label }
            val rect = Rect()
            assertTrue(label, button.getGlobalVisibleRect(rect))
            assertEquals(label, button.height, rect.height())
            assertTrue(label, rect.height() >= root.dp(48))
            return button
        }
        layout()
        checkAction(R.string.home_setup)
        activity.authority.markDisabled()
        for (message in listOf(R.string.phone_disabled, R.string.phone_revoked)) {
            activity.render(message)
            layout()
            checkAction(R.string.home_setup)
        }
        activity.authority.updateStatus(PhoneControlStatus.Unpaired)
        activity.render()
        click(R.string.home_setup)
        scan()
        fun checkScanner() {
            layout()
            checkAction(R.string.setup_cancel_scan)
            val area = activity.setup.panel.allViews.filterIsInstance<ScrollView>().single()
            assertFalse("Camera preview needs scrolling", area.canScrollVertically(1))
        }
        checkScanner()
        CameraFixture.frame(listOf("unrelated"))
        assertTrue(labels.any { it.isShown && it.text == activity.getString(R.string.setup_wrong_code) })
        checkScanner()
        click(R.string.setup_cancel_scan)
        activity.authority.markDisabled()
        activity.setup.begin()
        layout()
        val next = checkAction(R.string.setup_continue)
        if (scale == 1f) {
            val area = activity.setup.panel.allViews.filterIsInstance<ScrollView>().single()
            assertFalse("Two-minute instruction needs scrolling", area.canScrollVertically(1))
            assertTrue("Continue should keep its key icon", next.layout.text.startsWith("\uFFFC"))
        }
    }

    private fun badgeColour(): Int {
        val badge = activity.setup.panel.allViews.filterIsInstance<ImageView>().single { it.isShown }
        return requireNotNull((badge.background as GradientDrawable).color).defaultColor and 0xffffff
    }

    @Test
    fun verificationFailureAndCodeMismatchUseTheWarningBadge() {
        compare()
        click(R.string.setup_differ)
        assertEquals(0xFFDEDE, badgeColour())
        activity.setup.pairingError(R.string.setup_unverified)
        assertEquals(0xFFDEDE, badgeColour())
        val back = labels.filterIsInstance<Button>().single { it.isShown && it.text == activity.getString(R.string.setup_back_pair) }
        assertEquals("Back to Pairing should be primary", android.graphics.Color.WHITE, back.currentTextColor)
    }

    @Test
    @Config(qualifiers = "en-rUS-w412dp-h915dp-port-xhdpi")
    fun startHasAKeyAndPairingUsesTheBusyColour() {
        start(PhoneControlStatus.Disabled)
        assertEquals(PALE, badgeColour())
        activity.setup.pairingBusy(R.string.setup_pair_busy)
        assertEquals(0xDDEBFF, badgeColour())
    }

    @Test
    fun protectedActivityDeclinesRecentsSnapshots() {
        start(PhoneControlStatus.Disabled)
        assertFalse(activity.recentsEnabled)
    }

    private fun settings() {
        click(R.string.phone_tools_more)
        click(R.string.home_settings)
    }

    private fun checkScreenshots(allowed: Boolean) {
        assertEquals(allowed, activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE == 0)
        assertEquals(allowed, labels.any { it.isShown && it.text == "Screenshots on · Turn off" })
        assertFalse(activity.recentsEnabled)
    }

    private fun askForScreenshots(): Button {
        settings()
        button("Screenshots").performClick()
        checkScreenshots(false)
        val warning = labels.filter { it.isShown }.joinToString(" ") { it.text }
        for (phrase in listOf("recording", "screen sharing", "saved", "leave")) {
            assertTrue(phrase, warning.contains(phrase, ignoreCase = true))
        }
        return button("Allow screenshots")
    }

    private fun enableScreenshots() {
        askForScreenshots().performClick()
        checkScreenshots(true)
        assertTrue(button(activity.getString(R.string.phone_tools_more)).isShown)
    }

    @Test
    @Config(sdk = [30])
    fun screenshotsStayBlockedWithoutSeparateRecentsProtection() {
        start(PhoneControlStatus.Disabled, openSetup = false)
        settings()
        assertFalse(labels.any { it.isShown && it.text == "Screenshots" })
        audit()
    }

    @Test
    fun screenshotsRequireConsentAndTurnOffWithoutLeavingSessions() {
        start(PhoneControlStatus.Disabled, openSetup = false)
        checkScreenshots(false)
        val stale = askForScreenshots()
        click(android.R.string.cancel)
        stale.performClick()
        checkScreenshots(false)
        click(R.string.phone_sessions)
        enableScreenshots()
        button("Screenshots on · Turn off").performClick()
        checkScreenshots(false)
        assertEquals(0, PhoneScreenFixture.sends)
        assertNull(shadowOf(activity).nextStartedActivity)
    }

    @Test
    fun screenshotsEndOnPauseOrScreenOffAndNeverResumeSilently() {
        start(PhoneControlStatus.Disabled, openSetup = false)
        enableScreenshots()
        controller.pause()
        checkScreenshots(false)
        controller.resume()
        checkScreenshots(false)
        enableScreenshots()
        val power = shadowOf(activity.getSystemService(PowerManager::class.java))
        power.turnScreenOn(false)
        main.idle()
        checkScreenshots(false)
        power.turnScreenOn(true)
        main.idle()
        repeat(4) { drain() }
        checkScreenshots(false)
    }

    @Test
    fun screenshotsEndWhenSwitchingAppsInSplitScreenWithoutPausing() {
        start(PhoneControlStatus.Disabled, openSetup = false)
        enableScreenshots()
        controller.topActivityResumed(false)
        checkScreenshots(false)
        controller.topActivityResumed(true)
        checkScreenshots(false)
        val allow = askForScreenshots()
        controller.topActivityResumed(false)
        allow.performClick()
        checkScreenshots(false)
        controller.topActivityResumed(true)
        checkScreenshots(false)
    }

    @Test
    fun screenshotsEndBeforePairingAndStayBlockedThroughConfirmationAndReturn() {
        start(PhoneControlStatus.Unpaired, openSetup = false)
        enableScreenshots()
        settings()
        checkScreenshots(true)
        click(R.string.setup_pairing)
        checkScreenshots(false)
        scan()
        frame()
        click(R.string.phone_sessions)
        checkScreenshots(false)
    }

    @Test
    fun screenshotsEndBeforePhoneAccessAndStayBlockedThroughCodeAndReturn() {
        start(PhoneControlStatus.Disabled, openSetup = false)
        enableScreenshots()
        settings()
        click(R.string.phone_enable)
        checkScreenshots(false)
        click(R.string.setup_continue)
        drain()
        audit(comparing = true)
        click(R.string.phone_sessions)
        checkScreenshots(false)
        audit()
    }

    private fun scan() {
        click(R.string.pair_receiver)
        assertTrue(CameraFixture.running)
        assertNull(shadowOf(activity).nextStartedActivityForResult)
        audit()
    }

    private fun frame(expiry: Long = System.currentTimeMillis() + 600000) {
        val qr = JSONObject().put("v", 2).put("u", "https://laptop.example:7391")
            .put("i", "ab".repeat(32)).put("t", token).put("e", expiry)
        CameraFixture.frame(listOf(qr.toString()))
        drain()
        assertFalse(CameraFixture.running)
        audit()
    }

    @Test
    @SuppressLint("RestrictedApi") // This fixture owns WorkManager until the pairing has settled.
    fun protectedConfirmationRetainsThePinWithoutTheQrToken() {
        val app = RuntimeEnvironment.getApplication()
        val work = PausedExecutorService()
        WorkManager.initialize(app, Configuration.Builder().setExecutor(work).setTaskExecutor(work).build())
        try {
            start(PhoneControlStatus.Unpaired)
            scan()
            frame()
            assertNull(PairingStore(activity).load())
            PhoneScreenFixture.status = PhoneControlStatus.Disabled
            click(R.string.setup_pair)
            repeat(5) { drain() }
            val stored = requireNotNull(PairingStore(activity).load())
            assertEquals("https://laptop.example:7391", stored.receiverUrl)
            assertEquals("ab".repeat(32), stored.receiverIdentitySha256)
            assertTrue(labels.any { it.isShown && it.text == "Step 2 of 4" })
            audit()
        } finally {
            work.shutdownNow()
            WorkManagerImpl.getInstance(app).closeDatabase()
            WorkManagerImpl.setDelegate(null)
            ReflectionHelpers.setStaticField(WorkManagerImpl::class.java, "sDefaultInstance", null)
        }
    }

    @Test
    fun scannerRetiresFramesOnCancelExpiryAndPairingFailure() {
        start(PhoneControlStatus.Unpaired)
        scan()
        val stale = CameraFixture.frame
        click(R.string.setup_cancel_scan)
        assertFalse(CameraFixture.running)
        stale(listOf(token))
        audit()
        scan()
        frame(1)
        assertTrue(labels.any { it.isShown && it.text == "QR code expired" })
        scan()
        frame()
        assertTrue(labels.any { it.isShown && it.text == "Pair with this laptop?" })
        SetupReceiverFixture.failure = java.io.IOException(token)
        click(R.string.setup_pair)
        drain()
        assertTrue(labels.any { it.isShown && it.text == "Couldn’t pair this laptop" })
        assertNull(PairingStore(activity).load())
        audit()
    }

    @Test
    fun cameraClosesBeforeBackgroundingAndIgnoresRetiredResults() {
        start(PhoneControlStatus.Unpaired)
        scan()
        controller.pause()
        assertFalse(CameraFixture.running)
        assertFalse(activity.setup.panel.isShown)
        frame()
        assertNull(PairingStore(activity).load())
    }

    private fun compare() {
        start(PhoneControlStatus.Disabled)
        click(R.string.setup_continue)
        drain()
        audit(comparing = true)
    }

    @Test
    fun comparisonClearsBeforeRecentsEvenWithAnAnswerQueued() {
        compare()
        main.idleFor(Duration.ofSeconds(2))
        controller.pause()
        drain()
        assertFalse(activity.setup.panel.isShown)
        audit()
    }

    @Test
    fun comparisonClearsOnScreenLock() {
        compare()
        shadowOf(activity.getSystemService(PowerManager::class.java)).turnScreenOn(false)
        main.idle()
        audit()
    }

    private fun ended(reason: EnrollmentEnd?, expected: String) {
        compare()
        PhoneScreenFixture.endReason = reason
        if (reason == null) PhoneScreenFixture.enrollmentFailure = PhoneControlOutcome.UNAVAILABLE
        main.idleFor(Duration.ofSeconds(2))
        drain()
        assertTrue(labels.any { it.isShown && it.text == expected })
        audit()
    }

    @Test
    fun expired() = ended(EnrollmentEnd.EXPIRED, "Time is up")

    @Test
    fun cancelled() = ended(EnrollmentEnd.CANCELLED, "Approval cancelled")

    @Test
    fun refused() = ended(EnrollmentEnd.REFUSED, "Approval refused")

    @Test
    fun offline() = ended(null, "Connection lost")
}

private val View.allViews: Sequence<View>
    get() = sequence {
        yield(this@allViews)
        if (this@allViews is ViewGroup) {
            for (i in 0 until childCount) yieldAll(getChildAt(i).allViews)
        }
    }

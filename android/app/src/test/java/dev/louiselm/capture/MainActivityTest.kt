package dev.louiselm.capture

import android.Manifest
import android.annotation.SuppressLint
import android.app.AlertDialog
import android.content.Context
import android.graphics.Rect
import android.media.MediaMetadataRetriever
import android.net.ConnectivityManager
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.work.Configuration
import androidx.work.NetworkType
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.impl.StartStopToken
import androidx.work.impl.WorkManagerImpl
import androidx.work.impl.model.WorkGenerationalId
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNull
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
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import javax.crypto.spec.SecretKeySpec
import org.robolectric.annotation.LooperMode
import org.robolectric.shadows.ShadowDialog
import org.robolectric.shadows.ShadowMediaMetadataRetriever
import org.robolectric.util.ReflectionHelpers
import java.io.File
import java.util.concurrent.ExecutorService

/** Substitute only the hardware key. Use the actual installed pairing format and cipher. */
@Implements(PairingStore::class, isInAndroidSdk = false)
class UpdatePairingKey {
    @Implementation
    fun key(): javax.crypto.SecretKey = SecretKeySpec(ByteArray(32) { 5 }, "AES")
}

@Implements(PinnedHttps::class, isInAndroidSdk = false)
class SetupReceiverFixture {
    companion object {
        val uploaded = mutableListOf<String>()
        var code = 200
        var reply = "unknown_pairing"
        var failure: java.io.IOException? = null
        var receiver = 2
        var paired = 0

        @JvmStatic
        @Implementation(methodName = "connection")
        internal fun connection(url: String, pin: String): javax.net.ssl.HttpsURLConnection {
            assertFalse(Looper.getMainLooper().isCurrentThread)
            val pairing = url.endsWith("/v1/pair")
            val upload = url.contains("/v1/captures/")
            val health = url.endsWith("/v1/health")
            assertTrue(pairing || upload || health || url.endsWith("/v1/pairing-status"))
            assertTrue(pin == "ab".repeat(32))
            if (failure != null) throw checkNotNull(failure)
            return object : javax.net.ssl.HttpsURLConnection(java.net.URL(url)) {
                override fun getResponseCode(): Int {
                    if (upload) {
                        assertTrue(getRequestProperty("Authorization") == "Bearer " + "be".repeat(32))
                        uploaded.add(this.url.path.substringAfterLast('/'))
                    }
                    return code
                }
                override fun getInputStream(): java.io.InputStream {
                    if (health) return receiverHealth(receiver, identity = pin).toString().byteInputStream()
                    if (!pairing) return reply.byteInputStream()
                    paired++
                    reply = "paired"
                    return org.json.JSONObject().put("device_id", java.util.UUID.randomUUID().toString())
                        .put("credential", "be".repeat(32)).toString().byteInputStream()
                }
                override fun getOutputStream() = java.io.ByteArrayOutputStream()
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getCipherSuite() = error("unused")
                override fun getLocalCertificates(): Array<java.security.cert.Certificate>? = null
                override fun getServerCertificates(): Array<java.security.cert.Certificate> = error("unused")
            }
        }
    }
}

@Implements(className = "dev.louiselm.capture.LiveQrCamera", isInAndroidSdk = false)
class CameraFixture {
    @Implementation(methodName = "start")
    fun start(preview: androidx.camera.view.PreviewView, result: (List<String>?) -> Unit) {
        assertTrue(preview.isShown)
        assertFalse(running)
        running = true
        frame = result
    }

    @Implementation
    fun close() {
        running = false
    }

    companion object {
        var running = false
        var frame: (List<String>?) -> Unit = {}
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en")
@LooperMode(LooperMode.Mode.PAUSED)
class MainActivityTest {
    private lateinit var controller: ActivityController<MainActivity>
    private lateinit var activity: MainActivity
    private lateinit var sessions: PausedExecutorService
    private lateinit var executor: PausedExecutorService
    private lateinit var taskExecutor: PausedExecutorService
    private lateinit var workExecutor: PausedExecutorService
    private var workTime = System.currentTimeMillis()

    @Test
    @Config(shadows = [AttentionFixturePairing::class], instrumentedPackages = ["dev.louiselm.capture"])
    fun oldInboxCannotRepopulateHomeOrEraseSavedWork() {
        val id = recordFixture()
        drainStatus()
        controller.close()
        val preferences = activity.getSharedPreferences("attention-push", Context.MODE_PRIVATE)
        assertTrue(preferences.edit().putString("owner", "fixture-pair")
            .putLong("cached_generation", 7).putString("snapshot", sessionAttentionPayload).commit())
        createActivity()
        settleSetup()
        val labels = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }
        assertTrue(labels.contains("Sessions"))
        assertFalse(labels.any { it.contains("fixture-session") || it.contains("Attention inbox") })
        assertFalse(views(activity.window.decorView).any { it is PhoneSessionCard })
        assertEquals(sessionAttentionPayload, preferences.getString("snapshot", null))
        assertEquals(id, CaptureStore(activity).uploadableFor("aa".repeat(32)).single().id)
    }

    @Test
    fun launcherShowsSessionsWithOfflineRecordingAndOnlyHomeTools() {
        val labels = views(activity.window.decorView).filterIsInstance<TextView>().filter { it.isShown }.map { it.text.toString() }
        assertTrue("Open directly on Sessions", labels.contains("Sessions"))
        assertTrue(labels.contains("Record a note"))
        assertFalse(labels.contains("Attention inbox"))
        assertFalse(labels.contains("Phone control"))
        button(R.string.phone_tools_more).performClick()
        assertTrue(labels.contains("Saved"))
        assertTrue(labels.contains("Settings"))
        assertFalse(labels.contains("New Session"))
        assertFalse(activity.capture.pairButton.isShown)
    }

    @Test
    fun deniedMicrophoneLeavesHomeUsableAndIgnoresDuplicateResult() {
        shadowOf(activity).denyPermissions(Manifest.permission.RECORD_AUDIO)
        button(R.string.start_capture).performClick()
        val request = shadowOf(activity).lastRequestedPermission
        assertEquals(listOf(Manifest.permission.RECORD_AUDIO), request.requestedPermissions.toList())
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(-1))
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(0))
        assertTrue(button(R.string.start_capture).isEnabled)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.isShown && it.text == activity.getString(R.string.microphone_denied) })
    }

    @Before
    fun setUp() {
        val application = RuntimeEnvironment.getApplication()
        shadowOf(application)
            .grantPermissions(Manifest.permission.RECORD_AUDIO, "${application.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(application.getSystemService(android.app.KeyguardManager::class.java)).setIsDeviceLocked(false)
        shadowOf(application.getSystemService(android.os.PowerManager::class.java)).turnScreenOn(true)
        shadowOf(application.getSystemService(ConnectivityManager::class.java)).setActiveNetworkInfo(null)
        taskExecutor = PausedExecutorService()
        workExecutor = PausedExecutorService()
        WorkManager.initialize(application, Configuration.Builder()
            .setExecutor(workExecutor)
            .setTaskExecutor(taskExecutor)
            .setClock { workTime }
            .build())
        createActivity()
    }

    private fun createActivity() {
        controller = Robolectric.buildActivity(MainActivity::class.java)
        activity = controller.get()
        // Control the existing executor before onCreate, without a production
        // test hook. Tasks still run on a real background thread; UI work stays
        // queued on the paused main Looper. Assertions use buttons/text/files.
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        sessions = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", sessions)
        activity.removalExecutor.shutdown()
        ReflectionHelpers.setField(activity, "removalExecutor", sessions)
        executor = PausedExecutorService()
        ReflectionHelpers.getField<ExecutorService>(activity, "captureExecutor").shutdown()
        ReflectionHelpers.setField(activity, "captureExecutor", executor)
        controller.setup()
        drainStatus()
    }

    @After
    @SuppressLint("RestrictedApi") // Fixture owns WorkManager's database and singleton lifetime.
    fun tearDown() {
        try {
            if (::activity.isInitialized && !activity.isDestroyed) controller.close()
            if (::executor.isInitialized) executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
        } finally {
            if (::executor.isInitialized) executor.shutdownNow()
            if (::workExecutor.isInitialized) workExecutor.shutdownNow()
            if (::taskExecutor.isInitialized) taskExecutor.shutdownNow()
            // Robolectric does not reset this library's static singleton.
            if (WorkManagerImpl.isInitialized()) {
                WorkManagerImpl.getInstance(RuntimeEnvironment.getApplication()).closeDatabase()
            }
            WorkManagerImpl.setDelegate(null)
            ReflectionHelpers.setStaticField(WorkManagerImpl::class.java, "sDefaultInstance", null)
        }
    }

    @Test
    @Config(sdk = [30, 34, 37])
    fun recordingStaysAboveSystemInsetsWhileSessionsAreStillLoading() {
        val content = activity.findViewById<ViewGroup>(android.R.id.content)
        val insets = WindowInsetsCompat.Builder()
            .setInsets(WindowInsetsCompat.Type.systemBars(), Insets.of(0, 24, 0, 48))
            .setInsets(WindowInsetsCompat.Type.displayCutout(), Insets.of(12, 32, 0, 0))
            .build()
        repeat(2) { ViewCompat.dispatchApplyWindowInsets(content, insets) }
        content.measure(View.MeasureSpec.makeMeasureSpec(400, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(600, View.MeasureSpec.EXACTLY))
        content.layout(0, 0, 400, 600)
        fun bounds(view: View) = Rect().apply {
            view.getDrawingRect(this)
            content.offsetDescendantRectToMyCoords(view, this)
        }
        val page = activity.scroll.parent as ViewGroup
        val viewport = bounds(page).apply {
            left += page.paddingLeft
            top += page.paddingTop
            right -= page.paddingRight
            bottom -= page.paddingBottom
        }
        assertEquals(Rect(12, 32, 400, 552), viewport)
        val record = bounds(button(R.string.start_capture))
        assertTrue(record.top >= bounds(activity.scroll).bottom)
        assertTrue(viewport.contains(record))
        val id = startFixture()
        val timer = views(page).filterIsInstance<android.widget.Chronometer>().single()
        assertTrue(timer.isShown)
        timer.dispatchWindowVisibilityChanged(View.VISIBLE)
        val start = timer.text.toString()
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(3500))
        assertTrue("The timer should advance from $start, got ${timer.text}", timer.text.toString() != start)
        sessions.runAll()
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(button(R.string.stop_capture).isShown)
        button(R.string.stop_capture).performClick()
        drainStatus()
        assertTrue(File(activity.filesDir, "captures/$id/capture.json").isFile)
    }

    @Test
    @Config(sdk = [37], shadows = [UpdatePairingKey::class, PhoneScreenLocalKeyFixture::class],
        instrumentedPackages = ["dev.louiselm.capture"])
    fun launcherUpdateKeepsInstalledDataWithNetworkDenied() {
        controller.close()
        val app = RuntimeEnvironment.getApplication()
        // 0.1.0 at 1bfb7b79. These stores and keys are unchanged by Home.
        val receiver = "aa".repeat(32)
        val pairing = PairingConfig("https://example.invalid", receiver, "fixture", "fixture")
        PairingStore(app).save(pairing)
        val binding = PairingStore(app).binding()
        val grant = PhoneControlGrant("11".repeat(16), 1, receiver, phoneControlPairingBinding(pairing),
            "33".repeat(32), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(app).saveGrant(grant)
        val preferences = app.getSharedPreferences("phone-offline-settings-v1", Context.MODE_PRIVATE)
        assertTrue(preferences.edit().putLong("budget", 20_000_000L).commit())
        val captures = CaptureStore(app)
        fun note(value: Int): CaptureRecord {
            val pending = captures.begin()
            pending.file.writeBytes(byteArrayOf(value.toByte()))
            return captures.complete(pending, 1000, receiver)
        }
        val pending = note(1)
        val synced = note(2)
        assertTrue(captures.markUploaded(synced.id, receiver))
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        val drafts = PhoneDraftStore(File(app.filesDir, "phone-drafts-v1"))
        val target = PhoneControlTarget("44".repeat(16), "55".repeat(16))
        val source = PhoneOfflineSource(receiver, target, "Old Session", "mock", "/project")
        val draft = PhoneDraft(source, "local text", emptyList())
        assertEquals(PhoneDraftSave.SAVED, drafts.save(draft, key) { true })
        val copies = PhoneOfflineStore(File(app.filesDir, "phone-offline-v1"))
        val page = PhoneControlReply.SessionPage(target.controllerId, target.subjectId, "88".repeat(16), 1,
            "ready", listOf(PhoneControlEntry.Message(1, "assistant", "existing copy", false)), 0, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
        val now = System.currentTimeMillis()
        assertEquals(PhoneOfflineSave.SAVED, copies.save(source, sequenceOf(page), true, now, now, 20_000_000L, key) { true })

        createActivity()
        repeat(5) { sessions.runAll(); drainStatus() }
        assertTrue(button(R.string.start_capture).isShown)
        assertTrue(PairingStore(app).load() == pairing && PairingStore(app).binding() == binding)
        assertTrue(PhoneControlStore(app).grant() == grant)
        assertEquals(20_000_000L, activity.offline.offlineBudget())
        assertEquals(listOf(pending.id), captures.uploadableFor(receiver).map { it.id })
        assertEquals(listOf<Byte>(1), pending.audio.readBytes().toList())
        assertEquals(listOf<Byte>(2), synced.audio.readBytes().toList())
        assertEquals(draft.text, drafts.list(key).drafts.single().text)
        assertEquals(page.entries, copies.readPage(source, 0, key).entries)
        button(R.string.phone_tools_more).performClick()
        button(R.string.phone_saved).performClick()
        repeat(4) { sessions.runAll(); drainStatus() }
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && it.text.contains("Old Session")
        })
    }

    @Test
    @Config(shadows = [PhoneScreenClientFixture::class, PhoneScreenPairingFixture::class,
        PhoneScreenLocalKeyFixture::class, PhoneScreenAuthenticatorFixture::class],
        instrumentedPackages = ["dev.louiselm.capture"])
    fun noteSavesWhileReadOnlyRefreshWaitsAndWhenEditorStops() {
        PhoneScreenFixture.reset()
        PhoneScreenFixture.status = PhoneControlStatus.Granted(PhoneScreenFixture.grant)
        PhoneScreenFixture.operateSessions = false
        PhoneScreenFixture.sessionRows = listOf(PhoneControlSessionSummary(
            "01".repeat(16), "Read only", "mock", "/project", "ready", false, false))
        fun settle() = repeat(8) { sessions.runAll(); drainStatus() }
        settle()
        val card = views(activity.window.decorView).filterIsInstance<PhoneSessionCard>().single()
        assertTrue(card.isShown)
        button(R.string.phone_refresh).performClick()
        val first = startFixture()
        card.performClick()
        button(R.string.stop_capture).performClick()
        drainStatus() // Leave every Session request queued.
        assertTrue(File(activity.filesDir, "captures/$first/capture.json").isFile)
        PhoneScreenFixture.editorState = PhoneEditorState.STOPPED
        settle()
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.isShown && it.text == activity.getString(R.string.phone_sessions_stopped) })
        val second = recordFixture()
        drainStatus()
        assertEquals(setOf(first, second), CaptureStore(activity).uploadableFor("aa".repeat(32)).map { it.id }.toSet())
        assertNull(activity.sessionScreen.target)
        assertEquals(0, PhoneScreenFixture.prompts)
        assertEquals(0, PhoneScreenFixture.sendCalls)
        assertTrue(PhoneScreenFixture.receipts.isEmpty())
        assertFalse(File(activity.filesDir, "voice-captures-v1").listFiles().orEmpty().any())
    }

    @Test
    fun stoppedDuringPreparationCannotStartLateAndAllowsANewNote() {
        button(R.string.start_capture).performClick()
        controller.pause().stop()
        drainStatus()
        controller.restart().start().resume()
        drainStatus()
        assertTrue(button(R.string.start_capture).isEnabled)
        assertFalse(File(activity.filesDir, "captures").listFiles().orEmpty().any())
        val id = recordFixture()
        drainStatus()
        assertTrue(File(activity.filesDir, "captures/$id/capture.json").isFile)
    }

    @Test
    @Config(sdk = [30])
    @Suppress("DEPRECATION")
    fun backClosesTheMenuThenSettingsReturnsToHomeWithoutAccess() {
        button(R.string.phone_tools_more).performClick()
        activity.onBackPressed()
        assertFalse(button(R.string.home_settings).isShown)
        settings()
        assertFalse(button(R.string.start_capture).isShown)
        activity.onBackPressed()
        assertTrue(button(R.string.start_capture).isShown)
        assertFalse(activity.capture.pairButton.isShown)
        assertFalse(activity.isFinishing)
    }

    private fun settleSetup() = repeat(5) { sessions.runAll(); drainStatus() }

    private fun pairedHome(): PairingConfig {
        controller.close()
        val config = PairingConfig("https://example.invalid", "ab".repeat(32),
            java.util.UUID.randomUUID().toString(), "ca".repeat(32))
        PairingStore(activity).save(config)
        createActivity()
        settleSetup()
        return config
    }

    private fun shown(label: String) = views(activity.window.decorView).filterIsInstance<TextView>()
        .any { it.isShown && it.text.toString() == label }

    private fun offer(expiry: Long = System.currentTimeMillis() + 600000) =
        org.json.JSONObject().put("v", 2).put("u", "https://laptop.example:7391")
            .put("i", "ab".repeat(32)).put("t", "AF".repeat(32)).put("e", expiry).toString()

    @Test
    @Config(shadows = [UpdatePairingKey::class, SetupReceiverFixture::class, CameraFixture::class],
        instrumentedPackages = ["dev.louiselm.capture"])
    fun freshScanRequiresProtectedConfirmationAndUsesOnlyTheScannedPin() {
        settleSetup()
        val old = File(activity.cacheDir, "pairing-qr/pairing.jpg")
        check(requireNotNull(old.parentFile).mkdirs())
        old.writeText("retired camera output")
        shadowOf(activity).grantPermissions(Manifest.permission.CAMERA)
        button(R.string.home_setup).performClick()
        button(R.string.pair_receiver).performClick()
        settleSetup()
        assertTrue(CameraFixture.running)
        assertNull(shadowOf(activity).nextStartedActivityForResult)
        assertNull(PairingStore(activity).load())
        CameraFixture.frame(listOf(offer()))
        settleSetup()
        assertTrue(shown("Pair with this laptop?"))
        assertTrue(activity.window.attributes.flags and android.view.WindowManager.LayoutParams.FLAG_SECURE != 0)
        assertNull(PairingStore(activity).load())
        views(activity.setup.panel).filterIsInstance<Button>().single { it.isShown && it.text == "Pair phone" }.performClick()
        settleSetup()
        val paired = requireNotNull(PairingStore(activity).load())
        assertEquals("https://laptop.example:7391", paired.receiverUrl)
        assertEquals("ab".repeat(32), paired.receiverIdentitySha256)
        assertTrue(shown("Step 2 of 4"))
    }

    @Test
    @Config(shadows = [UpdatePairingKey::class, SetupReceiverFixture::class, CameraFixture::class],
        instrumentedPackages = ["dev.louiselm.capture"])
    fun unsupportedReceiverIsRefusedBeforePairingAndNamesTheUpdate() {
        settleSetup()
        shadowOf(activity).grantPermissions(Manifest.permission.CAMERA)
        button(R.string.home_setup).performClick()
        SetupReceiverFixture.paired = 0
        try {
            for ((offered, message) in listOf(1 to R.string.receiver_too_old, 3 to R.string.app_too_old, 2 to 0)) {
                SetupReceiverFixture.receiver = offered
                button(R.string.pair_receiver).performClick()
                settleSetup()
                CameraFixture.frame(listOf(offer()))
                settleSetup()
                views(activity.setup.panel).filterIsInstance<Button>().single { it.isShown && it.text == "Pair phone" }.performClick()
                settleSetup()
                // The code is still valid after the update: the receiver never saw it.
                assertEquals(if (message == 0) 1 else 0, SetupReceiverFixture.paired)
                assertEquals(message == 0, PairingStore(activity).load() != null)
                if (message != 0) {
                    assertTrue(shown("Update needed"))
                    assertTrue(shown(activity.getString(message)))
                }
            }
        } finally {
            SetupReceiverFixture.receiver = 2
        }
    }

    @Test
    @Config(shadows = [UpdatePairingKey::class, SetupReceiverFixture::class, CameraFixture::class],
        instrumentedPackages = ["dev.louiselm.capture"])
    fun forgottenPhoneStartsAtPairingAndKeepsItsNotes() {
        SetupReceiverFixture.reply = "unknown_pairing"
        SetupReceiverFixture.uploaded.clear()
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        val drafts = PhoneDraftStore(File(activity.filesDir, "phone-drafts-v1"))
        val saved = (1..9).map { index ->
            val target = PhoneControlTarget("44".repeat(16), "0$index".repeat(16))
            val source = PhoneOfflineSource("ab".repeat(32), target, "Session $index", "project-agent-$index",
                "/work/" + "a-long-folder-name/".repeat(8) + "project-$index")
            PhoneDraft(source, "Local text $index", emptyList())
        }
        for (draft in saved) assertEquals(PhoneDraftSave.SAVED, drafts.save(draft, key) { true })
        val original = pairedHome()
        val first = recordFixture()
        drainStatus()
        val id = recordFixture()
        drainStatus()
        assertTrue(shown("Your laptop no longer knows this phone."))
        assertTrue(shown("Pair phone"))
        button(R.string.setup_pair).performClick()
        settleSetup()
        assertTrue(shown("Step 1 of 4"))
        assertTrue(button(R.string.pair_receiver).isShown)
        assertTrue(PairingStore(activity).load() == original)
        val store = CaptureStore(activity)
        val owner = original.receiverIdentitySha256
        assertTrue(store.markUploadError(first, owner, "401"))
        val notes = store.uploadableFor(owner)
        assertEquals(setOf(first, id), notes.map { it.id }.toSet())
        shadowOf(activity).grantPermissions(Manifest.permission.CAMERA)
        button(R.string.pair_receiver).performClick()
        CameraFixture.frame(listOf(offer()))
        settleSetup()
        assertTrue(shown("Renew pairing?"))
        assertFalse(shown("Update address"))
        assertTrue(PairingStore(activity).load() == original)
        button(R.string.renew_pairing).performClick()
        settleSetup()
        assertTrue(shown("Step 2 of 4"))
        assertTrue(uploadWork().any { it.state == WorkInfo.State.ENQUEUED })
        val result = executor.submit { check(UploadWorker(activity, uploadParameters()).doWork() ==
            androidx.work.ListenableWorker.Result.success()) }
        executor.runAll()
        result.get()
        assertEquals(notes.map { it.id }, SetupReceiverFixture.uploaded)
        assertEquals(0, store.queueStatus().pending)
        assertTrue(notes.all { it.audio.isFile })
        assertTrue(drafts.list(key).drafts.toSet() == saved.toSet())
        SetupReceiverFixture.reply = "unknown_pairing"
    }

    @Test
    @Config(shadows = [UpdatePairingKey::class, SetupReceiverFixture::class],
        instrumentedPackages = ["dev.louiselm.capture"])
    fun onlyExactPinnedAnswerCanOfferPairingAgain() {
        fun stillPaired() {
            val original = pairedHome()
            assertTrue(PairingStore(activity).load() == original)
            assertFalse(shown("Pair phone"))
            assertTrue(shown(activity.getString(R.string.home_setup)))
        }
        try {
            for (status in listOf(401, 404, 500)) {
                SetupReceiverFixture.code = status
                stillPaired()
            }
            SetupReceiverFixture.code = 200
            SetupReceiverFixture.reply = "unknown_pairing "
            stillPaired()
            SetupReceiverFixture.reply = "unknown_pairing"
            SetupReceiverFixture.failure = java.net.SocketTimeoutException()
            stillPaired()
            SetupReceiverFixture.failure = javax.net.ssl.SSLHandshakeException("pin")
            stillPaired()
        } finally {
            SetupReceiverFixture.failure = null
        }
    }

    @Test
    fun onlyScanAsksForCameraAndDenialOffersSettings() {
        shadowOf(activity).denyPermissions(Manifest.permission.CAMERA)
        settings()
        button(R.string.setup_pairing).performClick()
        assertNull(shadowOf(activity).lastRequestedPermission)
        button(R.string.pair_receiver).performClick()
        drainStatus()
        val request = requireNotNull(shadowOf(activity).lastRequestedPermission)
        assertEquals(listOf(Manifest.permission.CAMERA), request.requestedPermissions.toList())
        controller.pause()
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(-1))
        controller.resume()
        settleSetup()
        assertTrue(shown("Open app settings"))
        assertTrue(shadowOf(activity).nextStartedActivityForResult?.intent?.action !=
            android.provider.MediaStore.ACTION_IMAGE_CAPTURE)
        button(R.string.setup_app_settings).performClick()
        assertEquals(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS, shadowOf(activity).nextStartedActivity.action)
    }

    @Test
    @Config(shadows = [CameraFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
    fun cameraPermissionCanBeRetriedAndOnlyContinuesWhenResumed() {
        settleSetup()
        shadowOf(activity).denyPermissions(Manifest.permission.CAMERA)
        shadowOf(activity.packageManager).setShouldShowRequestPermissionRationale(Manifest.permission.CAMERA, true)
        button(R.string.home_setup).performClick()
        button(R.string.pair_receiver).performClick()
        val request = shadowOf(activity).lastRequestedPermission
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(-1))
        assertTrue(shown("Allow camera access to scan the code."))
        // Manual delivery bypasses Activity.dispatchRequestPermissionsResult.
        ReflectionHelpers.setField(activity, "mHasCurrentPermissionsRequest", false)
        button(R.string.pair_receiver).performClick()
        controller.pause()
        shadowOf(activity).grantPermissions(Manifest.permission.CAMERA)
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(0))
        assertFalse(CameraFixture.running)
        controller.resume()
        settleSetup()
        assertTrue(CameraFixture.running)
        CameraFixture.frame(listOf(offer(1)))
        assertFalse(CameraFixture.running)
        assertTrue(shown("QR code expired"))
    }

    @Test
    @Config(sdk = [30, 34], shadows = [CameraFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
    @Suppress("DEPRECATION")
    fun liveScanRejectsOtherCodesStopsOnceAndFencesLateFrames() {
        settleSetup()
        shadowOf(activity).grantPermissions(Manifest.permission.CAMERA)
        fun scan(): (List<String>?) -> Unit {
            button(R.string.home_setup).performClick()
            button(R.string.pair_receiver).performClick()
            assertTrue(CameraFixture.running)
            assertTrue(activity.window.attributes.flags and android.view.WindowManager.LayoutParams.FLAG_SECURE != 0)
            assertNull(shadowOf(activity).nextStartedActivityForResult)
            assertFalse(File(activity.cacheDir, "pairing-qr").exists())
            return CameraFixture.frame
        }
        val back = scan()
        activity.onBackPressed()
        assertFalse(CameraFixture.running)
        val paused = scan()
        controller.pause()
        assertFalse(CameraFixture.running)
        controller.resume()
        settleSetup()
        activity.onBackPressed()
        val locked = scan()
        activity.suspendScreen()
        assertFalse(CameraFixture.running)
        controller.close()
        createActivity()
        settleSetup()
        val current = scan()
        for (old in listOf(back, paused, locked)) old(listOf(offer()))
        settleSetup()
        assertTrue(CameraFixture.running)
        for (bad in listOf("another code", offer() + "trailing", offer().replace("AF", "??"))) {
            current(listOf(bad))
            assertTrue(CameraFixture.running)
            assertTrue(views(activity.setup.panel).filterIsInstance<TextView>().any {
                it.isShown && it.text == "This is not a LouiseLM code." &&
                    it.accessibilityLiveRegion == View.ACCESSIBILITY_LIVE_REGION_POLITE
            })
        }
        current(listOf(offer()))
        assertFalse(CameraFixture.running)
        current(listOf(offer(1)))
        settleSetup()
        assertTrue(shown("Pair with this laptop?"))
        assertFalse(shown("QR code expired"))
        activity.onBackPressed()
        scan()(listOf(offer()))
        activity.onBackPressed()
        scan()
        settleSetup()
        assertTrue(CameraFixture.running)
        assertFalse(shown("Pair with this laptop?"))
        CameraFixture.frame(null)
        assertTrue(shown("Camera unavailable"))
    }

    private fun settings() {
        button(R.string.phone_tools_more).performClick()
        button(R.string.home_settings).performClick()
        assertFalse(activity.capture.pairButton.isShown)
        assertFalse(activity.capture.syncButton.isShown)
        assertFalse(activity.capture.notificationButton.isShown)
        for (row in listOf("Pairing", "Recording uploads", "Notifications", "Phone access", "Action history", "Offline storage")) {
            assertTrue(row, views(activity.window.decorView).filterIsInstance<Button>().any { it.isShown && it.text.toString() == row })
        }
    }

    @Test
    @Config(sdk = [30, 34, 37])
    fun notificationConfigurationAndPermissionNeverPreventRecording() {
        settings()
        button(R.string.setup_notify).performClick()
        button(R.string.attention_enable).performClick()
        if (android.os.Build.VERSION.SDK_INT >= 33) {
            val request = shadowOf(activity).lastRequestedPermission
            assertEquals(listOf(Manifest.permission.POST_NOTIFICATIONS), request.requestedPermissions.toList())
            activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(-1))
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
                .any { it.text.toString() == activity.getString(R.string.attention_notification_denied) })
        } else {
            assertEquals(null, shadowOf(activity).lastRequestedPermission)
            drainStatus()
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
                .any { it.text.toString() == activity.getString(R.string.attention_notification_failed) })
        }
        assertTrue(button(R.string.start_capture).isEnabled)
    }

    @Test
    @Config(sdk = [34], shadows = [UpdatePairingKey::class], instrumentedPackages = ["dev.louiselm.capture"])
    fun notificationPageFollowsRegistrationAndAndroidSettings() {
        pairedHome()
        val application = shadowOf(RuntimeEnvironment.getApplication())
        val state = AttentionState(activity)
        fun open(page: String, action: Int) {
            controller.pause().stop().restart().start().resume()
            settleSetup()
            assertTrue(page, shown(page))
            assertTrue(button(action).isShown)
            assertEquals(action == R.string.attention_enable, activity.capture.notificationButton.isShown)
        }
        settings()
        button(R.string.setup_notify).performClick()
        assertTrue(button(R.string.attention_enable).isShown)
        // A final refusal: Android will not ask again.
        button(R.string.attention_enable).performClick()
        val request = shadowOf(activity).lastRequestedPermission
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(-1))
        settleSetup()
        assertTrue(shown("Blocked by Android"))
        button(R.string.setup_alerts_settings).performClick()
        val opened = shadowOf(activity).nextStartedActivity
        assertEquals(android.provider.Settings.ACTION_APP_NOTIFICATION_SETTINGS, opened.action)
        assertEquals(activity.packageName, opened.getStringExtra(android.provider.Settings.EXTRA_APP_PACKAGE))
        application.grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        open("Get notifications", R.string.attention_enable)
        assertTrue(state.enable())
        open("Turning on notifications", R.string.setup_retry)
        // The laptop answered that it has no push settings. Trying again asks it again.
        assertTrue(state.unconfigured(checkNotNull(state.owner())))
        open("Set up your laptop first", R.string.setup_retry)
        assertTrue(state.enable())
        open("Turning on notifications", R.string.setup_retry)
        assertTrue(state.registered(checkNotNull(state.owner())))
        open("Notifications are on", R.string.setup_alerts_settings)
        // On in the app is not enough once Android blocks the channel.
        val manager = activity.getSystemService(android.app.NotificationManager::class.java)
        manager.createNotificationChannel(android.app.NotificationChannel(
            ATTENTION_CHANNEL, "Sessions", android.app.NotificationManager.IMPORTANCE_NONE))
        open("Blocked by Android", R.string.setup_alerts_settings)
        activity.setup.settings()
        assertTrue(shown("Blocked by Android"))
        manager.deleteNotificationChannel(ATTENTION_CHANNEL)
        application.denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        button(R.string.setup_notify).performClick()
        open("Blocked by Android", R.string.setup_alerts_settings)
    }

    @Test
    @Config(sdk = [37])
    fun receiverPermissionCancellationLeavesControlsUsable() {
        settings()
        assertEquals(null, shadowOf(activity).lastRequestedPermission)
        for (label in listOf(R.string.pair_receiver, R.string.sync_now)) {
            val status = activity.capture.statusView
            button(if (label == R.string.pair_receiver) R.string.setup_pairing else R.string.setup_uploads).performClick()
            button(label).performClick()
            val request = shadowOf(activity).lastRequestedPermission
            assertTrue(request != null)
            assertEquals(listOf(Manifest.permission.ACCESS_LOCAL_NETWORK), request.requestedPermissions.toList())
            activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf())
            assertEquals(activity.getString(R.string.local_network_denied), status.text.toString())
            if (label == R.string.pair_receiver) {
                assertTrue(activity.capture.pairButton.isEnabled)
                assertTrue(views(activity.window.decorView).filterIsInstance<Button>()
                    .any { it.isShown && it.text.toString() == "Open app settings" })
            } else assertTrue(button(label).isEnabled)
            button(R.string.phone_sessions).performClick()
        }
    }

    @Test
    @Config(sdk = [30, 34])
    fun olderAndroidSyncDoesNotRequestReceiverPermission() {
        settings()
        button(R.string.setup_uploads).performClick()
        val status = statusView()
        button(R.string.sync_now).performClick()
        assertEquals(null, shadowOf(activity).lastRequestedPermission)
        assertEquals(activity.getString(R.string.sync_queued), status.text.toString())
    }

    @Test
    @Config(sdk = [37])
    fun syncRequestsLocalNetworkPermissionBeforeQueueingWork() {
        settings()
        button(R.string.setup_uploads).performClick()
        val status = statusView()
        button(R.string.sync_now).performClick()
        val request = shadowOf(activity).lastRequestedPermission
        assertTrue(request != null)
        assertEquals(listOf(Manifest.permission.ACCESS_LOCAL_NETWORK), request.requestedPermissions.toList())
        assertFalse(status.text.contains(activity.getString(R.string.sync_queued)))
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(-1))
        assertTrue(status.text.contains("Local network access"))
        assertTrue(button(R.string.start_capture).isEnabled)
    }

    @Test
    @Config(sdk = [37])
    fun grantedNetworkPermissionContinuesSyncOnce() {
        settings()
        button(R.string.setup_uploads).performClick()
        val status = statusView()
        button(R.string.sync_now).performClick()
        val request = shadowOf(activity).lastRequestedPermission
        assertTrue(request != null)
        shadowOf(activity).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(0))
        assertEquals(activity.getString(R.string.sync_queued), status.text.toString())
        status.text = "settled"
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(0))
        assertEquals("settled", status.text.toString())
    }

    @Test
    @Config(sdk = [37])
    fun disposedActivityIgnoresPendingNetworkPermission() {
        settings()
        button(R.string.setup_uploads).performClick()
        val status = statusView()
        button(R.string.sync_now).performClick()
        val request = shadowOf(activity).lastRequestedPermission
        assertTrue(request != null)
        val before = status.text.toString()
        controller.close()
        activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf(0))
        assertEquals(before, status.text.toString())
    }

    @Test
    @Config(sdk = [34, 37])
    fun offlineCaptureShowsPendingAndAcknowledgementWithoutResuming() {
        // Observed on Android 14: capture ac7e076f-8def-487f-80bf-b5631a191c89,
        // codex/01a074f5-e592-72d1-9ccf-69e162d8cdfe, louiselm-qbr.1.15.
        val status = statusView()
        assertTrue(status.text.contains("Pending: 0"))
        val id = recordFixture()
        assertEquals(activity.getString(R.string.saving_status), status.text.toString())

        executor.runAll() // Store is durable; callback has not reached the UI.
        assertEquals(activity.getString(R.string.saving_status), status.text.toString())
        shadowOf(Looper.getMainLooper()).idle()
        drainStatus()

        assertTrue(status.text.toString(), status.text.contains("Pending: 1"))
        assertTrue(status.text.contains(activity.getString(R.string.saved_status, id)))
        assertFalse(File(activity.filesDir, "captures/$id/uploaded").exists())
        assertTrue(uploadWork().isEmpty()) // Unpaired recordings await confirmation.
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun destroyedActivityIgnoresQueuedCaptureCompletion() {
        assertTrue(uploadWork().isEmpty())
        val status = statusView()
        val id = recordFixture()
        executor.runAll() // Queue successful completion, then destroy its owner.
        val before = status.text.toString()
        controller.close()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(before, status.text.toString())
        assertTrue(File(activity.filesDir, "captures/$id/capture.json").isFile)
        val work = queuedUpload()
        createActivity()
        assertEquals(work.id, queuedUpload().id)
        assertEquals(id, CaptureStore(activity).uploadableFor("aa".repeat(32)).single().id)
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun damagedLeftOverRecordingIsShownAndDeletedOnlyAfterConfirmation() {
        controller.close()
        val store = CaptureStore(activity)
        val saved = store.begin()
        saved.file.writeBytes(byteArrayOf(1))
        store.complete(saved, 1000, "aa".repeat(32))
        val broken = store.begin()
        broken.file.writeBytes(byteArrayOf(1, 2, 3, 4)) // Audio without a readable duration.
        createActivity()
        drainStatus()

        assertTrue(shownText().any { it.contains("1 recording is damaged") && it.contains("Recording uploads") })
        settings()
        button(R.string.setup_uploads).performClick()
        assertTrue(shownText().any { it.contains("cannot be uploaded") && it.contains("still on this phone") })
        button(R.string.damaged_delete).performClick()
        val dialog = ShadowDialog.getLatestDialog() as AlertDialog
        dialog.getButton(AlertDialog.BUTTON_NEGATIVE).performClick()
        drainStatus()
        assertTrue(broken.file.isFile && broken.metadata.isFile)

        button(R.string.damaged_delete).performClick()
        (ShadowDialog.getLatestDialog() as AlertDialog).getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        drainStatus()
        assertFalse(broken.file.exists() || broken.metadata.exists())
        assertFalse(shownText().any { it.contains("damaged") })
        assertEquals(saved.id, store.uploadableFor("aa".repeat(32)).single().id)
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun onlyUnreadableAudioCountsAsDamaged() {
        val store = CaptureStore(activity)
        val empty = store.begin().also { it.file.writeBytes(byteArrayOf()) }
        val missing = store.begin()
        val readable = store.begin().also { it.file.writeBytes(byteArrayOf(1)) }
        ShadowMediaMetadataRetriever.addMetadata(
            readable.file.absolutePath, MediaMetadataRetriever.METADATA_KEY_DURATION, "23")
        assertEquals(emptySet<String>(), store.damaged())
        val broken = store.begin().also { it.file.writeBytes(byteArrayOf(1, 2)) }
        // Interrupted after the audio moved, before the capture was published.
        val moved = store.begin()
        File(moved.file.parentFile, ".incoming-${moved.id}").apply { mkdir() }.resolve("audio.m4a").writeBytes(byteArrayOf(3))
        assertEquals(setOf(broken.id, moved.id), store.damaged())

        store.recover("aa".repeat(32))
        assertEquals(readable.id, store.uploadableFor("aa".repeat(32)).single().id)
        store.deleteDamaged(setOf(broken.id, moved.id, readable.id, empty.id, missing.id, "../captures"))
        assertEquals(emptySet<String>(), store.damaged())
        assertEquals(readable.id, store.uploadableFor("aa".repeat(32)).single().id)
        assertTrue(empty.metadata.isFile && missing.metadata.isFile)
        assertFalse(File(moved.file.parentFile, ".incoming-${moved.id}").exists())
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun runningRecordingIsNeverShownAsDamaged() {
        startFixture()
        activity.capture.start() // A status check during the recording.
        drainStatus()
        assertFalse(shownText().any { it.contains("damaged") })
        button(R.string.stop_capture).performClick()
        drainStatus()
        assertFalse(shownText().any { it.contains("damaged") })
        assertEquals(1, CaptureStore(activity).uploadableFor("aa".repeat(32)).size)
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun reopeningReconcilesSaveInterruptedBeforeEnqueue() {
        controller.close()
        val store = CaptureStore(activity)
        val pending = store.begin()
        pending.file.writeBytes(byteArrayOf(1))
        store.complete(pending, 1000, "aa".repeat(32))
        assertTrue(uploadWork().isEmpty())

        createActivity()
        queuedUpload()
        assertTrue(statusView().text.contains("Pending: 1"))
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun backgroundStopQueuesBeforeMainThreadCompletion() {
        val id = startFixture()
        controller.pause().stop()
        executor.runAll()
        queuedUpload()
        assertEquals(id, CaptureStore(activity).uploadableFor("aa".repeat(32)).single().id)
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun failedSaveDoesNotQueueWork() {
        val status = statusView()
        button(R.string.start_capture).performClick()
        drainStatus()
        button(R.string.stop_capture).performClick() // No audio bytes.
        drainStatus()
        assertTrue(status.text.contains("recorder produced no audio"))
        assertTrue(uploadWork().isEmpty())
    }

    @Test
    @Config(
        sdk = [37],
        shadows = [AttentionFixturePairing::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun deniedReceiverAccessKeepsRecordingLocalAcrossRestart() {
        val id = recordFixture()
        drainStatus()
        controller.close()
        createActivity()
        assertEquals(id, CaptureStore(activity).uploadableFor("aa".repeat(32)).single().id)
        assertTrue(uploadWork().isEmpty())
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun reopeningSkipsUnownedMigratedRejectedAndUploadedCaptures() {
        controller.close()
        val store = CaptureStore(activity)
        val owner = "aa".repeat(32)
        fun save(receiver: String?): String {
            val pending = store.begin()
            pending.file.writeBytes(byteArrayOf(1))
            return store.complete(pending, 1000, receiver).id
        }
        save(null)
        save(owner)
        assertEquals(1, store.migratePending(owner, "bb".repeat(32)))
        assertTrue(store.markUploadError(save(owner), owner, "413", tooLarge = true))
        assertTrue(store.markUploadError(save(owner), owner, "401"))
        assertTrue(store.markUploaded(save(owner), owner))

        createActivity()
        assertTrue(uploadWork().isEmpty())
        assertEquals(4, store.queueStatus().pending)
    }

    private fun uploadWork(): List<WorkInfo> {
        val result = WorkManager.getInstance(RuntimeEnvironment.getApplication())
            .getWorkInfosForUniqueWork(UploadWorker.UNIQUE_WORK)
        taskExecutor.runAll() // Persist and query work, leaving workers paused.
        return result.get()
    }

    private fun queuedUpload(): WorkInfo {
        val work = uploadWork()
        assertEquals(1, work.size)
        val upload = work.single()
        assertEquals(WorkInfo.State.ENQUEUED, upload.state)
        assertEquals(NetworkType.CONNECTED, upload.constraints.requiredNetworkType)
        return upload
    }

    @SuppressLint("RestrictedApi") // Start only the queued upload. WorkManager delivers its real result to the Activity.
    private fun runUpload(): WorkInfo {
        val work = queuedUpload()
        workTime = work.nextScheduleTimeMillis
        val token = StartStopToken(WorkGenerationalId(work.id.toString(), work.generation))
        val started = taskExecutor.submit<Boolean> { WorkManagerImpl.getInstance(activity).processor.startWork(token) }
        // Drain worker completion, database invalidation and LiveData delivery before the queue read.
        do {
            taskExecutor.runAll()
            workExecutor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
        } while (taskExecutor.hasQueuedTasks() || workExecutor.hasQueuedTasks())
        assertTrue(started.get())
        drainStatus()
        return uploadWork().single()
    }

    private fun withTwoWaitingUploads(test: () -> Unit) {
        controller.close()
        val store = CaptureStore(activity)
        repeat(2) {
            val note = store.begin()
            note.file.writeBytes(byteArrayOf(1))
            store.complete(note, 1000, "aa".repeat(32))
        }
        createActivity()
        settings()
        assertTrue(shown("2 notes waiting"))
        button(R.string.setup_uploads).performClick()
        assertOpenUploads(2, "2 notes waiting")
        try {
            test()
        } finally {
            UploadEndpoint.health = { receiverHealth() }
            UploadEndpoint.respond = { error("unexpected upload") }
        }
    }

    private fun assertOpenUploads(pending: Int, summary: String) {
        assertTrue(statusView().isShown)
        val details = statusView().text.toString()
        assertTrue(details, details.contains("Pending: $pending ·"))
        assertTrue(shownText().toString(), shown(summary))
        // Check the Settings row before navigating back can refresh it.
        val row = button(R.string.setup_uploads).parent as View
        assertEquals("Recording uploads. $summary", row.contentDescription)
    }

    private fun assertUploadsSynced() {
        val queue = CaptureStore(activity).queueStatus()
        assertEquals(0, queue.pending)
        val time = android.text.format.DateFormat.format("yyyy-MM-dd HH:mm", requireNotNull(queue.lastSyncAtMs))
        val details = statusView().text.toString()
        assertTrue(details, details.contains("Pending: 0 · oldest: none"))
        assertTrue(details, details.contains("Last sync: $time\nNeed attention: 0\nLatest failure: none"))
        val summary = "Last sync · $time"
        assertOpenUploads(0, summary)
        button(R.string.phone_sessions).performClick()
        assertTrue(button(R.string.setup_uploads).isShown)
        assertTrue(shown(summary))
    }

    @Test
    @Config(shadows = [AttentionFixturePairing::class, UploadEndpoint::class],
        instrumentedPackages = ["dev.louiselm.capture"])
    fun syncNowRefreshesOpenUploadsAfterReceiverIdentityMismatch() = withTwoWaitingUploads {
        UploadEndpoint.health = { receiverHealth(identity = "bb".repeat(32)) }
        button(R.string.sync_now).performClick()
        assertEquals(WorkInfo.State.FAILED, runUpload().state)
        assertEquals(2, CaptureStore(activity).queueStatus().pending)
        assertOpenUploads(2, "2 notes waiting")
        val details = statusView().text.toString()
        assertTrue(details, details.contains("Need attention: 1\nLatest failure: receiver identity does not match pairing"))

        UploadEndpoint.health = { receiverHealth() }
        UploadEndpoint.respond = { 201 }
        button(R.string.sync_now).performClick()
        assertEquals(WorkInfo.State.SUCCEEDED, runUpload().state)
        assertUploadsSynced()
    }

    @Test
    @Config(shadows = [AttentionFixturePairing::class, UploadEndpoint::class],
        instrumentedPackages = ["dev.louiselm.capture"])
    fun backgroundRetryRefreshesOpenUploadsAfterEachAttempt() = withTwoWaitingUploads {
        val replies = listOf(503, 201, 503, 201).iterator()
        UploadEndpoint.respond = { replies.next() }
        assertEquals(WorkInfo.State.ENQUEUED, runUpload().state)
        assertOpenUploads(2, "2 notes waiting")

        assertEquals(WorkInfo.State.ENQUEUED, runUpload().state)
        assertEquals(1, CaptureStore(activity).queueStatus().pending)
        assertOpenUploads(1, "1 note waiting")

        assertEquals(WorkInfo.State.SUCCEEDED, runUpload().state)
        assertUploadsSynced()
    }

    @Test
    fun uploadCompletingBeforeQueueReadPreservesAcknowledgement() {
        val status = statusView()
        val id = recordFixture()
        executor.runAll()
        shadowOf(Looper.getMainLooper()).idle() // Queue refresh submitted, not read yet.

        // Model a fast upload's durable outcome, not a live HTTPS request or
        // WorkManager scheduler. The queue read must see the new state.
        val receiver = "a".repeat(64)
        val store = CaptureStore(activity)
        assertEquals(1, store.assignUnowned(receiver))
        assertTrue(store.markUploaded(id, receiver))
        drainStatus()

        assertTrue(status.text.toString(), status.text.contains("Pending: 0"))
        assertTrue(status.text.contains(activity.getString(R.string.saved_status, id)))
        assertTrue(File(activity.filesDir, "captures/$id/capture.json").isFile)
    }

    @Test
    fun oversizedRecordingStillShowsItsUuidAndActionAfterRestart() {
        val id = recordFixture()
        drainStatus()
        val receiver = "a".repeat(64)
        val store = CaptureStore(activity)
        assertEquals(1, store.assignUnowned(receiver))
        val reason = activity.getString(R.string.capture_too_large, id)
        assertTrue(store.markUploadError(id, receiver, reason, tooLarge = true))
        controller.close()
        drainStatus()
        createActivity()

        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>().any {
            it.isShown && it.text.contains("1 upload needs attention") && it.text.contains("Settings")
        })
        settings()
        button(R.string.setup_uploads).performClick()
        assertTrue(statusView().isShown)
        val status = statusView().text
        assertTrue(status.contains("Pending: 1"))
        assertTrue(status.contains("Need attention: 1"))
        assertTrue(status.contains("Latest failure: $reason"))
    }

    @Test
    fun destroyedActivityIgnoresQueuedStatusRender() {
        val status = statusView()
        recordFixture()
        executor.runAll()
        shadowOf(Looper.getMainLooper()).idle() // Completion requests queue refresh.
        executor.runAll() // Queue snapshot is ready, but its UI callback is pending.
        val before = status.text.toString()
        controller.close()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(before, status.text.toString())
    }

    private fun recordFixture(): String {
        val id = startFixture()
        button(R.string.stop_capture).performClick()
        return id
    }

    private fun startFixture(): String {
        button(R.string.start_capture).performClick()
        drainStatus()
        // Robolectric shadows MediaRecorder: no microphone or real audio. Only
        // the app-private test file is populated so the real store can finalize.
        val metadata = File(activity.filesDir, "captures").listFiles().orEmpty()
            .single { it.name.startsWith(".recording-") && it.extension == "json" }
        val id = metadata.name.removePrefix(".recording-").removeSuffix(".json")
        File(metadata.parentFile, ".recording-$id.m4a").writeBytes(byteArrayOf(1, 2, 3, 4))
        return id
    }

    private fun drainStatus() {
        executor.runAll()
        shadowOf(Looper.getMainLooper()).idle()
        executor.runAll()
        shadowOf(Looper.getMainLooper()).idle()
    }

    private fun button(text: Int): Button = views(activity.window.decorView)
        .filterIsInstance<Button>().single { it.text == activity.getString(text) }

    private fun shownText(): List<String> = views(activity.window.decorView).filterIsInstance<TextView>()
        .filter { it.isShown }.map { it.text.toString() }.toList()

    private fun statusView(): TextView = activity.capture.statusView

    private fun views(root: View): Sequence<View> = sequence {
        yield(root)
        if (root is ViewGroup) {
            for (index in 0 until root.childCount) yieldAll(views(root.getChildAt(index)))
        }
    }
}

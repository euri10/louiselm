package dev.louiselm.capture

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.graphics.Rect
import android.net.ConnectivityManager
import android.os.Looper
import android.text.Spanned
import android.text.style.ClickableSpan
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.work.Configuration
import androidx.work.NetworkType
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.impl.WorkManagerImpl
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
import org.robolectric.annotation.LooperMode
import org.robolectric.util.ReflectionHelpers
import java.io.File
import java.util.concurrent.ExecutorService

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en")
@LooperMode(LooperMode.Mode.PAUSED)
class MainActivityTest {
    private lateinit var controller: ActivityController<MainActivity>
    private lateinit var activity: MainActivity
    private lateinit var executor: PausedExecutorService
    private lateinit var taskExecutor: PausedExecutorService
    private lateinit var workExecutor: PausedExecutorService

    @Test
    fun phoneControlOpensFromTheCaptureScreen() {
        button(R.string.phone_open).performClick()
        val launched = shadowOf(activity).nextStartedActivity
        assertEquals(PhoneControlActivity::class.java.name, launched.component?.className)
    }

    @Before
    fun setUp() {
        val application = RuntimeEnvironment.getApplication()
        shadowOf(application)
            .grantPermissions(Manifest.permission.RECORD_AUDIO)
        shadowOf(application.getSystemService(ConnectivityManager::class.java)).setActiveNetworkInfo(null)
        taskExecutor = PausedExecutorService()
        workExecutor = PausedExecutorService()
        WorkManager.initialize(application, Configuration.Builder()
            .setExecutor(workExecutor)
            .setTaskExecutor(taskExecutor)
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
        executor = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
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
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun savedPromotionRemainsReadOnlyAndCachedAfterAcknowledgementAndOfflineRestart() {
        val options = activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE)
        val payload = """{"generation":15,"items":[{
          "subject_kind":"run","subject_id":"11111111-2222-4333-8444-555555555555",
          "kind":"promotion_pending","source_operation_id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
          "created_at_ms":1,"eligible":false,"reason":"Saved result awaits review",
          "linked_run_id":null,"stage":null,"result_id":"saved-result-1"
        }]}"""
        options.edit().putString("payload", payload).commit()
        shadowOf(activity).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        button(R.string.attention_retry).performClick()
        drainStatus()
        fun checkCard() {
            val labels = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
            assertTrue(labels.contains("Saved result awaits review"))
            assertTrue(labels.contains("Saved result: saved-result-1"))
            assertTrue(labels.contains(activity.getString(R.string.phone_saved_pending_note)))
            assertFalse(views(activity.window.decorView).filterIsInstance<Button>().any { it.text.toString() in listOf("Accept", "Discard", "Resume") })
        }
        checkCard()
        views(activity.window.decorView).filterIsInstance<Button>().single { it.text.toString() == "Review saved work" }.performClick()
        val launched = shadowOf(activity).nextStartedActivity
        assertEquals("11111111-2222-4333-8444-555555555555", launched.getStringExtra(PhoneControlActivity.RUN_ID))
        assertEquals("saved-result-1", launched.getStringExtra("dev.louiselm.capture.RESULT_ID"))
        assertEquals("saved-result-1", AttentionState(activity).cached("fixture-pair")?.items?.single()?.resultId)
        options.edit().putBoolean("offline", true).commit()
        controller.close()
        drainStatus()
        createActivity()
        checkCard()
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun sessionNamesAppearAlongsideIdsAndSurviveOfflineRestart() {
        val item = JSONObject(invalidatedAttentionPayload).getJSONArray("items").getJSONObject(0)
        val items = JSONArray()
        for ((id, name) in listOf("named" to "Android inbox polish", "unnamed" to "session-24", "older" to null)) {
            items.put(JSONObject(item.toString()).put("subject_id", id).put("session_name", name))
        }
        val options = activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE)
        options.edit().putString("payload", JSONObject().put("generation", 12).put("items", items).toString()).commit()
        button(R.string.attention_retry).performClick()
        drainStatus()
        fun checkLabels() {
            val labels = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
            for (name in listOf("Android inbox polish", "session-24")) assertTrue(labels.contains(name))
            for (id in listOf("named", "unnamed", "older")) assertTrue(labels.contains("Session: $id"))
        }
        checkLabels()
        options.edit().putBoolean("offline", true).commit()
        controller.close()
        drainStatus()
        createActivity()
        checkLabels()
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun refreshShowsBusyUntilUiCompletionAndAllowsRetryAfterOfflineFailure() {
        val refresh = button(R.string.attention_retry)
        val options = activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE)
        val fetches = options.getInt("fetches", 0)
        refresh.performClick()
        assertFalse(refresh.isEnabled)
        assertEquals("Refreshing inbox…", refresh.text.toString())
        controller.newIntent(Intent(activity, MainActivity::class.java).setAction(ATTENTION_INBOX_ACTION))
        executor.runAll()
        assertEquals(fetches + 1, options.getInt("fetches", 0))
        assertFalse(refresh.isEnabled) // The background result has not reached the screen yet.
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(refresh.isEnabled)
        assertEquals(activity.getString(R.string.attention_retry), refresh.text.toString())
        drainStatus()
        activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE).edit()
            .putBoolean("offline", true).commit()
        refresh.performClick()
        assertFalse(refresh.isEnabled)
        drainStatus()
        assertTrue(refresh.isEnabled)
        assertEquals(activity.getString(R.string.attention_retry), refresh.text.toString())
        val labels = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertTrue(labels.any { it.contains("Cached inbox") && it.contains("may have changed") })
        assertTrue(labels.contains("Skill supply is unverified"))
    }

    @Test
    @Config(
        sdk = [30, 34, 37],
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun longInboxKeepsControlsBeforeCardsAndReachableInsideSystemInsets() {
        shadowOf(activity).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        val items = JSONArray()
        repeat(60) { index ->
            items.put(JSONObject().put("subject_kind", "session").put("subject_id", "session-$index")
                .put("kind", "turn_ready").put("reason", "Agent turn is ready")
                .put("source_operation_id", "11111111-2222-4333-8444-555555555555")
                .put("created_at_ms", 123).put("eligible", true))
        }
        activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE).edit()
            .putString("payload", JSONObject().put("generation", 10).put("items", items).toString()).commit()
        button(R.string.attention_retry).performClick()
        drainStatus()
        val page = views(activity.window.decorView).filterIsInstance<ScrollView>().single()
        val insets = WindowInsetsCompat.Builder()
            .setInsets(WindowInsetsCompat.Type.systemBars(), Insets.of(0, 24, 0, 48))
            .setInsets(WindowInsetsCompat.Type.displayCutout(), Insets.of(12, 32, 0, 0))
            .build()
        repeat(2) { ViewCompat.dispatchApplyWindowInsets(page, insets) }
        assertEquals(12, page.paddingLeft)
        assertEquals(32, page.paddingTop)
        assertEquals(48, page.paddingBottom)
        page.measure(View.MeasureSpec.makeMeasureSpec(400, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(600, View.MeasureSpec.EXACTLY))
        page.layout(0, 0, 400, 600)
        val headings = views(page).filterIsInstance<TextView>().filter { it.text == "Agent turn is ready" }.toList()
        assertEquals(60, headings.size)
        val firstCard = Rect()
        headings.first().getDrawingRect(firstCard)
        page.offsetDescendantRectToMyCoords(headings.first(), firstCard)
        for (label in listOf(R.string.attention_retry, R.string.attention_enable,
            R.string.start_capture, R.string.pair_receiver, R.string.sync_now)) {
            val control = button(label)
            val bounds = Rect()
            control.getDrawingRect(bounds)
            page.offsetDescendantRectToMyCoords(control, bounds)
            assertTrue("Controls must precede the expanding inbox", bounds.bottom <= firstCard.top)
            page.scrollTo(0, bounds.top - page.paddingTop)
            val visible = Rect()
            assertTrue(control.getGlobalVisibleRect(visible))
            assertEquals(control.height, visible.height())
            assertTrue(control.isEnabled)
        }
        // The bottom of the final card is scrollable above navigation too.
        page.isSmoothScrollingEnabled = false
        page.fullScroll(View.FOCUS_DOWN)
        val finalCard = headings.last().parent as View
        val visible = Rect()
        assertTrue(finalCard.getGlobalVisibleRect(visible))
        assertTrue(visible.bottom <= page.height - page.paddingBottom)
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun refreshDiscardsOldPairingCompletionAndSettlesForTheNewReceiver() {
        val refresh = button(R.string.attention_retry)
        refresh.performClick()
        executor.runAll() // Old receiver result is waiting for the UI.
        activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE).edit()
            .putString("binding", "replacement-pair")
            .putString("payload", "{\"generation\":1,\"items\":[]}").commit()
        shadowOf(Looper.getMainLooper()).idle()
        assertFalse(refresh.isEnabled)
        assertEquals("Refreshing inbox…", refresh.text.toString())
        drainStatus()
        assertTrue(refresh.isEnabled)
        assertEquals(activity.getString(R.string.attention_retry), refresh.text.toString())
        assertEquals(AttentionSnapshot(1, emptyList()), AttentionState(activity).cached("replacement-pair"))
        val labels = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertTrue(labels.contains(activity.getString(R.string.attention_empty)))
        assertFalse(labels.contains("Skill supply is unverified"))
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun refreshStopsBusyButRemainsDisabledWhenReceiverNeedsRepair() {
        val refresh = button(R.string.attention_retry)
        activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE).edit()
            .putString("payload", "{}").commit()
        refresh.performClick()
        assertEquals("Refreshing inbox…", refresh.text.toString())
        drainStatus()
        assertEquals(activity.getString(R.string.attention_retry), refresh.text.toString())
        assertFalse(refresh.isEnabled)
        assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
            .any { it.text.contains("Inbox requires operator action") })
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun invalidatedEvidenceRendersFromPrivateInbox() {
        button(R.string.attention_retry).performClick()
        drainStatus()
        val text = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }
        assertTrue(text.contains("Skill supply is unverified"))
        assertTrue(text.contains(activity.getString(R.string.attention_session, "invalidated-session")))
        assertFalse(text.any { it.contains("invalid Attention inbox") })
        assertEquals(7L, AttentionState(activity).cached("fixture-pair")?.generation)
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun tappingSessionAttentionCarriesItsExactIncarnation() {
        val value = JSONObject(invalidatedAttentionPayload)
        value.getJSONArray("items").getJSONObject(0).put("phone_control", JSONObject()
            .put("controller_id", "aa".repeat(16)).put("subject_id", "bb".repeat(16)))
        activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE).edit()
            .putString("payload", value.toString()).commit()
        button(R.string.attention_retry).performClick()
        drainStatus()
        button(R.string.phone_open_session).performClick()
        val launched = shadowOf(activity).nextStartedActivity
        assertEquals(PhoneControlActivity::class.java.name, launched.component?.className)
        assertEquals("aa".repeat(16), launched.getStringExtra(PhoneControlActivity.CONTROLLER_ID))
        assertEquals("bb".repeat(16), launched.getStringExtra(PhoneControlActivity.SUBJECT_ID))
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun returningFromStaleBulkDismissalRefreshesAllFourCards() {
        fun publish(generation: Long, stopped: Int) {
            val items = JSONArray()
            for (index in 1..4) {
                items.put(JSONObject().put("subject_kind", "session").put("subject_id", "turn-$index")
                    .put("kind", "turn_ready").put("reason", "Agent turn is ready")
                    .put("source_operation_id", "11111111-2222-4333-8444-55555555555$index")
                    .put("created_at_ms", 123).put("eligible", true).put("stopped", index <= stopped))
            }
            activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE).edit()
                .putString("payload", JSONObject().put("generation", generation).put("items", items).toString()).commit()
        }
        publish(42, 4)
        button(R.string.attention_retry).performClick()
        drainStatus()
        button(R.string.attention_dismiss_all_stopped).performClick()
        assertEquals(42L, shadowOf(activity).nextStartedActivity.getLongExtra(PhoneControlActivity.ATTENTION_GENERATION, -1))
        controller.pause()
        publish(43, 3)
        controller.resume()
        drainStatus()
        val labels = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertEquals(3, labels.count { it == "Dismiss stopped" })
        for (index in 1..4) assertTrue(labels.any { it.contains("turn-$index") })
        assertEquals(null, shadowOf(activity).nextStartedActivity)
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun stoppedAttentionOffersSingleAndBulkActionsWithoutSelectingUnknownCards() {
        fun item(id: String, operation: String, stopped: Boolean) = JSONObject()
            .put("subject_kind", "session").put("subject_id", id).put("kind", "turn_ready")
            .put("reason", "Agent turn is ready").put("source_operation_id", operation)
            .put("created_at_ms", 123).put("eligible", true).put("stopped", stopped)
        val items = JSONArray()
            .put(item("stopped-one", "11111111-2222-4333-8444-555555555555", true))
            .put(item("unknown", "22222222-3333-4444-8555-666666666666", false))
        activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE).edit()
            .putString("payload", JSONObject().put("generation", 42).put("items", items).toString()).commit()
        button(R.string.attention_retry).performClick()
        drainStatus()
        val buttons = views(activity.window.decorView).filterIsInstance<Button>().toList()
        assertEquals(1, buttons.count { it.text == "Dismiss stopped" })
        assertEquals(1, buttons.count { it.text == "Dismiss all stopped" })
        assertEquals(1, buttons.count { it.text == "View recorded results" })
        buttons.single { it.text == "Dismiss stopped" }.performClick()
        val launched = shadowOf(activity).nextStartedActivity
        assertEquals(PhoneControlActivity::class.java.name, launched.component?.className)
        assertEquals(42L, launched.getLongExtra("dev.louiselm.capture.ATTENTION_GENERATION", -1))
        assertEquals("11111111-2222-4333-8444-555555555555",
            launched.getStringExtra("dev.louiselm.capture.ATTENTION_OPERATION_ID"))
        assertEquals("single", launched.getStringExtra("dev.louiselm.capture.ATTENTION_DISMISS"))
        buttons.single { it.text == "Dismiss all stopped" }.performClick()
        val bulk = shadowOf(activity).nextStartedActivity
        assertEquals(1, bulk.getIntExtra(PhoneControlActivity.ATTENTION_COUNT, -1))
        assertEquals("all", bulk.getStringExtra("dev.louiselm.capture.ATTENTION_DISMISS"))
        assertEquals(42L, bulk.getLongExtra("dev.louiselm.capture.ATTENTION_GENERATION", -1))
        assertEquals(null, bulk.getStringExtra("dev.louiselm.capture.ATTENTION_OPERATION_ID"))
        buttons.single { it.text == "View recorded results" }.performClick()
        val recorded = shadowOf(activity).nextStartedActivity
        assertTrue(recorded.getBooleanExtra("dev.louiselm.capture.ATTENTION_RECORDED", false))
        assertEquals(42L, recorded.getLongExtra("dev.louiselm.capture.ATTENTION_GENERATION", -1))
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun tappingRunAttentionCarriesOnlyTheExactDurableRunIdentity() {
        val runId = "11111111-1111-4111-8111-111111111111"
        val item = JSONObject().put("subject_kind", "run").put("subject_id", runId)
            .put("kind", "run_parked").put("reason", "Run is Parked").put("source_operation_id", SUPPLY_REQUEST)
            .put("created_at_ms", 123).put("eligible", true)
        val payload = JSONObject().put("generation", 13).put("items", JSONArray().put(item))
        activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE).edit()
            .putString("payload", payload.toString()).commit()
        button(R.string.attention_retry).performClick()
        drainStatus()
        button(R.string.phone_open_run).performClick()
        val launched = shadowOf(activity).nextStartedActivity
        assertEquals(PhoneControlActivity::class.java.name, launched.component?.className)
        assertEquals(runId, launched.getStringExtra(PhoneControlActivity.RUN_ID))
        assertEquals(null, launched.getStringExtra(PhoneControlActivity.CONTROLLER_ID))
        assertEquals(null, launched.getStringExtra(PhoneControlActivity.SUBJECT_ID))
        assertEquals(runId, AttentionState(activity).cached("fixture-pair")?.items?.single()?.subjectId)
    }

    @Test
    @Config(
        sdk = [30, 34, 37],
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun supplyCardsAreAccessibleReadOnlyAndKeepLabelsInert() {
        showSupplyInbox()
        val labels = views(activity.window.decorView).filterIsInstance<TextView>().toList()
        assertEquals(2, labels.count { it.text.toString() == "Endorsement was withdrawn" })
        assertTrue(labels.any { it.text.toString() == "Package: $supplyPackageDigest" })
        assertTrue(labels.any { it.text.toString() == "Endorser: $SUPPLY_ENDORSER" })
        assertTrue(labels.any { it.text.toString() == "Admission relied on this Endorsement (relied_on)" })
        assertTrue(labels.any { it.text.toString() == "Endorsement names this package (subject_only)" })
        val approval = labels.single { it.text.toString() == "Skill approval is pending" }
        val approvalCard = approval.parent as ViewGroup
        assertEquals(
            listOf("Skill approval is pending", "Local supply", "Request: $SUPPLY_REQUEST"),
            views(approvalCard).filterIsInstance<TextView>().map { it.text.toString() }.toList(),
        )
        val headings = labels.filter { it.text.toString() in listOf("Endorsement was withdrawn", "Skill approval is pending") }
        for (heading in headings) {
            val card = heading.parent as ViewGroup
            assertTrue(heading.isAccessibilityHeading)
            assertTrue(card.isScreenReaderFocusable)
            assertFalse(views(card).any { it is Button || it.isClickable || it.isLongClickable })
            for (label in views(card).filterIsInstance<TextView>()) {
                assertEquals(label.text.toString(), label.createAccessibilityNodeInfo().text.toString())
                assertEquals(0, label.autoLinkMask)
                val text = label.text
                if (text is Spanned) assertTrue(text.getSpans(0, text.length, ClickableSpan::class.java).isEmpty())
            }
        }
        assertEquals(3, AttentionState(activity).cached("fixture-pair")?.items?.size)
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun supplyCardsSurviveOfflineRestartAndIgnoreQueuedRenderAfterDestruction() {
        showSupplyInbox()
        val before = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertTrue(before.contains("Endorser: $SUPPLY_ENDORSER"))
        val options = activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE)
        options.edit().putBoolean("offline", true).commit()
        controller.close()
        drainStatus()
        createActivity()
        var labels = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertTrue(labels.contains("Endorser: $SUPPLY_ENDORSER"))
        assertTrue(labels.any { it.contains("receiver is offline") })
        options.edit().putBoolean("offline", false).putString("payload", "{\"generation\":10,\"items\":[]}").commit()
        val refresh = button(R.string.attention_retry)
        controller.newIntent(Intent(activity, MainActivity::class.java).setAction(ATTENTION_INBOX_ACTION))
        executor.runAll() // Fetch completes off-thread; its UI render is still queued.
        controller.close()
        shadowOf(Looper.getMainLooper()).idle()
        labels = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertTrue(labels.contains("Endorser: $SUPPLY_ENDORSER"))
        assertEquals(9L, AttentionState(activity).cached("fixture-pair")?.generation)
        assertEquals("Refreshing inbox…", refresh.text.toString())
        assertFalse(refresh.isEnabled) // Destroyed Views are not updated by the late completion.
    }

    @Test
    @Config(
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun supplyRefreshKeepsIneligibleCardsUpdatesMetadataAndAcceptsAuthoritativeClear() {
        showSupplyInbox()
        val options = activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE)
        val withdrawal = supplyWithdrawal().put("eligible", false).apply {
            getJSONObject("withdrawal").put("endorser", "Renamed reviewer").put("urgency", "subject_only")
        }
        val session = JSONObject(invalidatedAttentionPayload).getJSONArray("items").getJSONObject(0)
        val run = JSONObject().put("subject_kind", "run").put("subject_id", SUPPLY_REQUEST)
            .put("kind", "run_parked").put("reason", "Run is Parked").put("source_operation_id", SUPPLY_REQUEST)
            .put("created_at_ms", 123).put("eligible", true).put("stage", "review/execute")
        val payload = JSONObject().put("generation", 10).put("items", JSONArray().put(withdrawal).put(session).put(run))
        options.edit().putString("payload", payload.toString()).commit()
        button(R.string.attention_retry).performClick()
        drainStatus()
        fun text(): List<String> = views(activity.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }.toList()
        assertTrue(text().contains("Endorser: Renamed reviewer"))
        assertFalse(text().contains("Endorser: $SUPPLY_ENDORSER"))
        assertFalse(text().contains("Admission relied on this Endorsement (relied_on)"))
        assertTrue(text().contains("Endorsement names this package (subject_only)"))
        assertTrue(text().contains("Session: invalidated-session"))
        assertTrue(text().contains("Run: $SUPPLY_REQUEST"))
        assertTrue(text().contains("Stage: review/execute"))
        assertFalse(checkNotNull(AttentionState(activity).cached("fixture-pair")).items.first().eligible)
        options.edit().putString("payload", supplyAttentionPayload()).commit() // Older response cannot undo the update.
        button(R.string.attention_retry).performClick()
        drainStatus()
        assertTrue(text().contains("Endorser: Renamed reviewer"))
        assertEquals(10L, AttentionState(activity).cached("fixture-pair")?.generation)
        options.edit().putString("payload", "{\"generation\":11,\"items\":[]}").commit()
        button(R.string.attention_retry).performClick()
        drainStatus()
        assertTrue(text().contains(activity.getString(R.string.attention_empty)))
        assertFalse(text().contains("Endorsement was withdrawn"))
        assertFalse(text().contains("Run is Parked"))
        assertEquals(AttentionSnapshot(11, emptyList()), AttentionState(activity).cached("fixture-pair"))
    }

    @Test
    fun notificationTapRefreshesInboxAndIgnoresLateCompletionAfterDestruction() {
        val inbox = views(activity.window.decorView).filterIsInstance<TextView>()
            .single { it.text.toString() == activity.getString(R.string.attention_unpaired) }
        inbox.text = "stale screen"
        controller.newIntent(Intent(activity, MainActivity::class.java).setAction(ATTENTION_INBOX_ACTION))
        drainStatus()
        assertEquals(activity.getString(R.string.attention_unpaired), inbox.text.toString())
        assertFalse(button(R.string.attention_retry).isEnabled)
        controller.newIntent(Intent(activity, MainActivity::class.java).setAction(ATTENTION_INBOX_ACTION))
        controller.close()
        inbox.text = "destroyed screen"
        drainStatus()
        assertEquals("destroyed screen", inbox.text.toString())
    }

    @Test
    @Config(sdk = [30, 34, 37])
    fun notificationConfigurationAndPermissionNeverPreventRecording() {
        button(R.string.attention_enable).performClick()
        if (!BuildConfig.FIREBASE_ENABLED) {
            assertEquals(null, shadowOf(activity).lastRequestedPermission)
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
                .any { it.text.toString() == activity.getString(R.string.attention_not_configured) })
        } else if (android.os.Build.VERSION.SDK_INT >= 33) {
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
    @Config(sdk = [37])
    fun receiverPermissionCancellationLeavesControlsUsable() {
        val status = statusView()
        assertEquals(null, shadowOf(activity).lastRequestedPermission)
        for (label in listOf(R.string.pair_receiver, R.string.attention_retry)) {
            button(label).performClick()
            val request = shadowOf(activity).lastRequestedPermission
            assertTrue(request != null)
            assertEquals(listOf(Manifest.permission.ACCESS_LOCAL_NETWORK), request.requestedPermissions.toList())
            activity.onRequestPermissionsResult(request.requestCode, request.requestedPermissions, intArrayOf())
            assertEquals(activity.getString(R.string.local_network_denied), status.text.toString())
            assertTrue(button(label).isEnabled)
        }
    }

    @Test
    @Config(sdk = [37])
    fun attentionRevocationWhileQueuedStillAllowsRequestingPermission() {
        shadowOf(activity).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        button(R.string.attention_retry).performClick()
        shadowOf(activity).denyPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        drainStatus()
        assertTrue(button(R.string.attention_retry).isEnabled)
    }

    @Test
    @Config(sdk = [30, 34])
    fun olderAndroidSyncDoesNotRequestReceiverPermission() {
        val status = statusView()
        button(R.string.sync_now).performClick()
        assertEquals(null, shadowOf(activity).lastRequestedPermission)
        assertEquals(activity.getString(R.string.sync_queued), status.text.toString())
    }

    @Test
    @Config(sdk = [37])
    fun syncRequestsLocalNetworkPermissionBeforeQueueingWork() {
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
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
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
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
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
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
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
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
        instrumentedPackages = ["dev.louiselm.capture"],
    )
    fun failedSaveDoesNotQueueWork() {
        val status = statusView()
        button(R.string.start_capture).performClick()
        button(R.string.stop_capture).performClick() // No audio bytes.
        drainStatus()
        assertTrue(status.text.contains("recorder produced no audio"))
        assertTrue(uploadWork().isEmpty())
    }

    @Test
    @Config(
        sdk = [37],
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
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
        shadows = [AttentionFixturePairing::class, AttentionFixtureReceiver::class],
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

    private fun showSupplyInbox() {
        activity.getSharedPreferences("attention-fixture", Context.MODE_PRIVATE).edit()
            .putString("payload", supplyAttentionPayload()).commit()
        shadowOf(activity).grantPermissions(Manifest.permission.ACCESS_LOCAL_NETWORK)
        button(R.string.attention_retry).performClick()
        drainStatus()
    }

    private fun recordFixture(): String {
        val id = startFixture()
        button(R.string.stop_capture).performClick()
        return id
    }

    private fun startFixture(): String {
        button(R.string.start_capture).performClick()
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

    private fun statusView(): TextView = views(activity.window.decorView)
        .filterIsInstance<TextView>().single { it.text.contains("Pending:") }

    private fun views(root: View): Sequence<View> = sequence {
        yield(root)
        if (root is ViewGroup) {
            for (index in 0 until root.childCount) yieldAll(views(root.getChildAt(index)))
        }
    }
}

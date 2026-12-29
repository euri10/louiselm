package dev.louiselm.capture

import android.app.KeyguardManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Rect
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.RadioButton
import android.widget.TextView
import androidx.core.view.children
import java.io.File
import java.net.Socket
import java.security.MessageDigest
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.util.concurrent.PausedExecutorService
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.annotation.LooperMode
import org.robolectric.util.ReflectionHelpers

private val ViewGroup.descendants: Sequence<View>
    get() = sequence {
        for (child in children) {
            yield(child)
            if (child is ViewGroup) yieldAll(child.descendants)
        }
    }

private const val PROMPT = "Check that two clicks place one order."
private const val FINDING = "The test clicks “Place order” once, then waits for the shop to reply."
private const val PLAN = "I added a second click before the reply. I’ll check that only one order goes through."
private const val EDIT = "Edit checkout.test.js"
private const val COMMAND = "npm test -- checkout"
private const val RESULT = "Two clicks now place one order. 12 tests passed."
private const val WIDTH = 1080
private const val HEIGHT = 2424
private const val STRIP_HEIGHT = 1440

/** Supply typed receiver replies at the transport boundary. Only an Answer changes the story. */
private class Checkout(private val grant: PhoneControlGrant) {
    private val controller = "aa".repeat(16)
    private val read = "44".repeat(16)
    private val act = "55".repeat(16)
    private val permission = PhoneCurrentPermission(COMMAND, listOf("Allow once", "Reject"),
        false, """["$COMMAND"]""")
    var answer: PhoneActionRecord? = null
        private set

    private fun row(index: Int, name: String, id: String, status: String) = PhoneControlSessionSummary(
        "0$index".repeat(16), name, "demo", "/checkout", status, false, false,
        sessionId = "demo/$id", localId = "session-$index")

    val transport: PhoneControlTransport = { _, path, body, maySend ->
        check(!Looper.getMainLooper().isCurrentThread && maySend())
        when (path) {
            "challenge" -> PhoneControlReply.Challenge(grant.grantId, 1, grant.receiverIdentity,
                "66".repeat(16), "77".repeat(32), 1000)
            "unlock" -> {
                val reading = body.getJSONObject("proof").getString("enrolled_key_hash") == grant.readKeyHash
                PhoneControlReply.Unlocked(grant.grantId, 1, if (reading) read else act, 1000, 2000, !reading)
            }
            "request" -> request(body.getJSONObject("request"))
            "end" -> PhoneControlReply.Ended(body.getString("period_id"))
            else -> error("Unexpected endpoint")
        }
    }

    private fun request(request: JSONObject): PhoneControlReply {
        val id = request.getString("operation_id")
        val revision = if (answer == null) 1L else 2L
        val tests = row(3, "Tests", "b", if (answer == null) "waiting_permission" else "ready")
        return when (request.getInt("action")) {
            48 -> PhoneControlReply.ControllerList(id, listOf(controller), "", PhoneEditorState.RUNNING, controller)
            49 -> PhoneControlReply.SessionList(controller, id,
                listOf(row(1, "Coordinator", "checkout", "prompting"),
                    row(2, "Fix", "a", "ready").copy(unreadTurnId = "12".repeat(16)), tests)
                    .filter { it.subjectId > request.getString("payload").take(32) },
                "", revision, false, 0, operateSessions = true)
            1 -> PhoneControlReply.SessionPage(controller, tests.subjectId, id, revision, tests.status,
                buildList {
                    add(PhoneControlEntry.Message(1, "user", PROMPT, false))
                    add(PhoneControlEntry.Message(2, "assistant", FINDING, false))
                    add(PhoneControlEntry.Tool(3, "edit", EDIT, "completed", "", false))
                    add(PhoneControlEntry.Message(4, "assistant", PLAN, false))
                    if (answer != null) {
                        add(PhoneControlEntry.Tool(5, "checkout", COMMAND, "completed", "", false))
                        add(PhoneControlEntry.Message(6, "assistant", RESULT, false))
                    }
                },
                0, true, PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false),
                currentPermission = permission.takeIf { answer == null }, operateSessions = true)
            4 -> {
                check(answer == null)
                assertEquals(controller, request.getString("controller_id"))
                assertEquals(tests.subjectId, request.getString("subject_id"))
                assertEquals(act, request.getString("period_id"))
                assertEquals(revision, request.getLong("expected_revision"))
                assertEquals(phoneControlHex(phoneControlAnswerPayload(revision, 1)), request.getString("payload"))
                val proof = "88".repeat(32)
                val record = PhoneActionRecord(id, grant.receiverIdentity, controller, tests.subjectId, 4,
                    request.getString("payload_hash"), grant.grantId, 1, act, revision, 1, 2,
                    PhoneActionState.COMPLETED, proof, proof, proof, proof)
                answer = record
                PhoneControlReply.ActionHistory(id, record)
            }
            2 -> PhoneControlReply.ActionHistory(id, checkNotNull(answer))
            else -> error("Unexpected request")
        }
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en-rUS-w411dp-h923dp-port-notnight-420dpi",
    shadows = [PhoneScreenPairingFixture::class, EndToEndKeysFixture::class,
        EndToEndAuthenticatorFixture::class, PhoneScreenLocalKeyFixture::class],
    instrumentedPackages = ["dev.louiselm.capture"])
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneShowcaseTest {
    @Test
    fun answerFromSessions() = record(null)

    @Test
    @Config(shadows = [EndToEndPairingFixture::class, EndToEndKeysFixture::class,
        EndToEndAuthenticatorFixture::class, PhoneScreenLocalKeyFixture::class])
    fun answerOverHttps() = record(requireNotNull(System.getenv("LOUISELM_E2E_GRANT")))

    private fun record(grantId: String?) {
        RuntimeEnvironment.setFontScale(1.15f)
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        val pairing = requireNotNull(PairingStore(app).load())
        val keyHash = MessageDigest.getInstance("SHA-256").digest(PhoneControlKeys().publicKey())
        val grant = PhoneControlGrant(grantId ?: "11".repeat(16), 1, pairing.receiverIdentitySha256,
            phoneControlPairingBinding(pairing), phoneControlHex(keyHash), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(app).saveGrant(grant)
        val story = if (grantId == null) Checkout(grant) else null
        val strip = Bitmap.createBitmap(WIDTH * 3, STRIP_HEIGHT, Bitmap.Config.ARGB_8888)
        val screen = Robolectric.buildActivity(MainActivity::class.java)
        val activity = screen.get()
        val worker = PausedExecutorService()
        activity.networkExecutor.shutdown()
        ReflectionHelpers.setField(activity, "networkExecutor", worker)
        val main = shadowOf(Looper.getMainLooper())
        fun settle() {
            main.idle()
            while (worker.hasQueuedTasks()) {
                worker.runAll()
                main.idle()
            }
        }
        try {
            screen.create()
            if (story != null) activity.client = PhoneControlClient(app, transport = story.transport)
            val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
            var created = false
            activity.pendingActionsStore = PendingPhoneActionStore(app, { create ->
                if (create) created = true
                if (created) key else null
            })
            screen.start().resume().visible()
            val root = activity.findViewById<ViewGroup>(android.R.id.content)
            val views = root.descendants.filter { it.isShown }
            fun button(id: Int) = views.filterIsInstance<Button>().single { it.text.toString() == activity.getString(id) }
            fun showLastTool(count: Int, title: String) {
                val groups = views.filterIsInstance<Button>().filter { it.text.toString() == "1 tool" }.toList()
                assertEquals(count, groups.size)
                check(groups.last().performClick())
                check(views.showsSessionName("✓ $title · Completed"))
            }
            settle()
            val cards = views.filterIsInstance<PhoneSessionCard>().toList()
            assertEquals(3, cards.size)
            check(cards.first().descendants.showsSessionName("Tests"))
            draw(root, "sessions", strip, 0)
            check(cards.first().performClick())
            settle()
            val choices = views.filterIsInstance<RadioButton>().toList()
            assertEquals(listOf("Allow once", "Reject"), choices.map { it.text.toString() })
            val answer = button(R.string.phone_answer)
            check(!answer.isEnabled && choices.first().isEnabled)
            check(views.filterIsInstance<TextView>().count { COMMAND in it.text } == 1)
            check(!views.showsSessionName(RESULT))
            if (story == null) {
                draw(root, "request", strip, 1)
            } else {
                check(views.showsSessionName(FINDING) && views.showsSessionName(PLAN)) {
                    "Missing checkout test explanation before Answer"
                }
                showLastTool(1, EDIT)
            }
            choices.first().performClick()
            check(choices.first().isChecked && answer.isEnabled && story?.answer == null)
            draw(root, "permission", strip, 1)
            fun submit() {
                check(answer.performClick())
                settle()
            }
            if (story == null) {
                val port = requireNotNull(System.getenv("LOUISELM_E2E_ANSWER_PORT")).toInt()
                Socket("127.0.0.1", port).use { socket ->
                    socket.soTimeout = 30_000
                    socket.getOutputStream().write('S'.code)
                    check(socket.getInputStream().read() == '+'.code)
                    submit()
                    check(socket.getInputStream().read() == '+'.code)
                }
            } else {
                submit()
                check(story.answer != null)
            }
            check(button(R.string.phone_refresh).performClick())
            settle()
            check(views.none { it is RadioButton } && views.showsSessionName(RESULT))
            showLastTool(if (story == null) 1 else 2, COMMAND)
            draw(root, "result", strip, 2)
            strip.save("story")
        } finally {
            strip.recycle()
            screen.close()
            worker.runAll()
            worker.shutdownNow()
        }
    }

    private fun draw(root: ViewGroup, name: String, strip: Bitmap, column: Int) {
        root.measure(View.MeasureSpec.makeMeasureSpec(WIDTH, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(HEIGHT, View.MeasureSpec.EXACTLY))
        root.layout(0, 0, WIDTH, HEIGHT)
        // Check the actual text before writing any pixels. Never log unexpected text.
        val allowed = setOf("Sessions", "Refresh", "⋮", "Session menu", "Lock actions", "Record a note",
            "Permission needed · checkout", "Tests", "session-3 · demo/b", "Model responding · checkout",
            "Coordinator", "session-1 · demo/…eckout", "Your turn · checkout", "Unread answer · checkout",
            "Fix", "session-2 · demo/a",
            "session-3 (Tests)", "checkout · demo", "Check that two clicks place one order.",
            FINDING, "✓ Edit checkout.test.js · Completed", PLAN,
            "Permission needed", "Command\nnpm test -- checkout", "Allow once",
            "Reject", "Stop", "Answer", "Actions unlocked · 5 min left", "1 tool",
            "✓ npm test -- checkout · Completed", "demo", "Two clicks now place one order. 12 tests passed.",
            "Your turn", "Reply", "Choose an option to answer.", "Unread answer",
            "Accepted. Delivery not confirmed.", "Completed.")
        for (view in root.descendants.filterIsInstance<TextView>().filter { it.isShown }) {
            check(view.text.toString() in allowed && view.hint.isNullOrEmpty()) { "Unexpected text on $name" }
        }
        root.jumpDrawablesToCurrentState()
        val bitmap = Bitmap.createBitmap(WIDTH, HEIGHT, Bitmap.Config.ARGB_8888)
        try {
            root.draw(Canvas(bitmap))
            bitmap.save(name)
            val top = if (column == 0) 0 else HEIGHT - STRIP_HEIGHT
            val source = Rect(0, top, WIDTH, top + STRIP_HEIGHT)
            val dest = Rect(column * WIDTH, 0, (column + 1) * WIDTH, STRIP_HEIGHT)
            Canvas(strip).drawBitmap(bitmap, source, dest, null)
        } finally {
            bitmap.recycle()
        }
    }

    private fun Bitmap.save(name: String) {
        File(requireNotNull(System.getProperty("louiselm.showcase")), "$name.png").outputStream().use {
            check(compress(Bitmap.CompressFormat.PNG, 100, it))
        }
    }
}

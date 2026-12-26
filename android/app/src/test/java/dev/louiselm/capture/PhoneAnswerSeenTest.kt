package dev.louiselm.capture

import android.content.Context
import java.security.MessageDigest
import java.security.Signature
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [PhoneControlPairingFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
class PhoneAnswerSeenTest {
    private val controller = "11".repeat(16)
    private val subject = "22".repeat(16)
    private val turn = "af".repeat(16)
    private val wire = """{"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":"$controller","subject_id":"$subject",
        "operation_id":"${"03".repeat(16)}","revision":12,"status":"ready","operate_sessions":false,
        "failure":"usage_limit","unread_turn_id":"$turn","answer_seq":4,
        "entries":[{"kind":"message","seq":4,"role":"assistant","text":"A","truncated":false}],
        "next_before":0,"complete":false,"source":{"replay":"not_applicable","archive":"unavailable",
        "redaction":"present","missing":false,"truncated":false}}"""

    @Test
    fun onlyIntactLiveAnswersIdentifyAReceipt() {
        val page = parsePhoneControlReply(wire.toByteArray())
        assertTrue(page is PhoneControlReply.SessionPage)
        for (invalid in listOf(
            wire.replace("\"v\":5", "\"v\":4"), wire.replace(turn, "00".repeat(16)),
            wire.replace("usage_limit", "limit"), wire.replace("assistant", "user"),
            wire.replace("\"A\"", "\"\""), wire.replaceFirst("false}", "true}"),
            wire.replace("\"answer_seq\":4", "\"answer_seq\":3"), wire.replace("\"unread_turn_id\":\"$turn\",", ""),
        )) assertTrue(parsePhoneControlReply(invalid.toByteArray()) is PhoneControlReply.Failure)
        // A resumed Session keeps these flags. Its new answers can still be read.
        val resumed = wire.replace("not_applicable", "unverified").replace("\"missing\":false", "\"missing\":true")
        assertTrue((parsePhoneControlReply(resumed.toByteArray()) as PhoneControlReply.SessionPage).hasIntactAnswer())
        val saved = encodePhoneOfflinePage(page as PhoneControlReply.SessionPage)
        assertFalse(saved.decodeToString().contains(turn))
        assertFalse(saved.decodeToString().contains("answer_seq"))
        assertEquals(2, JSONObject(saved.decodeToString()).getInt("v"))
        assertTrue(parsePhoneControlReply(saved) is PhoneControlReply.Failure)
    }

    @Test
    fun olderPagesCannotChangeUnreadOrFailureStateOrSupplyAReceipt() {
        val page = parsePhoneControlReply(wire.toByteArray()) as PhoneControlReply.SessionPage
        val newest = page.copy(nextBefore = 4)
        val older = page.copy(answerSeq = null, entries = listOf(PhoneControlEntry.Message(2, "assistant", "older", false)))
        for (invalid in listOf(older.copy(unreadTurnId = null), older.copy(failure = "warning"), older.copy(answerSeq = 2))) {
            val result = rebuildPhoneSessionRange(newest, 2, 500, { _, _, _ -> PhoneControlResult.Value(invalid) },
                { throw AssertionError("unexpected restart") })
            assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), result)
        }
        val mixed = reconcilePhoneSessionPages(newest, older.copy(failure = "error"), 500,
            { _, _, _ -> throw AssertionError("unexpected older read") }, { throw AssertionError("unexpected restart") })
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), mixed)
    }

    @Test
    fun receiptUsesOnlyReadAuthorityAndCorrelatesTheExactPage() {
        val app = RuntimeEnvironment.getApplication()
        app.getSharedPreferences("phone-control-v1", Context.MODE_PRIVATE).edit().clear().commit()
        app.getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE).edit().clear().commit()
        val enrolled = phoneControlWorkingKey()
        val working = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey() = phoneControlPublicKey(enrolled.public)
            override fun publicKey() = phoneControlPublicKey(enrolled.public)
            override fun signingOperation(): Signature = error("no Act key")
        }
        val config = requireNotNull(PairingStore(app).load())
        val grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(app).saveGrant(grant)
        val period = PhoneControlPeriod(grant, "22".repeat(16), working.private, 0, readOnly = true)
        val page = parsePhoneControlReply(wire.toByteArray()) as PhoneControlReply.SessionPage
        assertEquals(turn, page.unreadTurnId)
        assertEquals(4L, page.answerSeq)
        assertEquals("usage_limit", page.failure)
        val operations = mutableSetOf<String>()
        var mismatch = ""
        var visible = true
        val client = PhoneControlClient(app, keys) { _, path, body, _ ->
            assertEquals("request", path)
            val signed = body.getJSONObject("request")
            assertEquals(89, signed.getInt("action"))
            assertEquals(0, signed.getInt("interaction"))
            assertEquals("01$turn", signed.getString("payload"))
            assertEquals(12L, signed.getLong("expected_revision"))
            val operation = signed.getString("operation_id")
            assertTrue(operations.add(operation))
            val request = PhoneControlRequest(grant.grantId, grant.revision, period.periodId, grant.receiverIdentity,
                controller, subject, phoneControlHex("01$turn"), operation, 12, false, 89)
            assertTrue(Signature.getInstance("SHA256withECDSA").run {
                initVerify(working.public)
                update(request.transcript())
                verify(phoneControlHex(signed.getString("signature")))
            })
            val ack = JSONObject().put("v", 1).put("type", "answer_seen").put("controller_id", controller)
                .put("subject_id", subject).put("operation_id", operation).put("turn_id", turn).put("revision", 13)
            when (mismatch) {
                "" -> Unit
                "revision" -> ack.put(mismatch, 12)
                "hidden" -> visible = false
                else -> ack.put(mismatch, "fe".repeat(16))
            }
            parsePhoneControlReply(ack.toString().toByteArray())
        }
        fun send() = client.markAnswerSeen(period, page, 10) { visible }
        assertTrue(send() is PhoneControlResult.Value)
        for (field in listOf("operation_id", "controller_id", "subject_id", "turn_id", "revision", "extra")) {
            mismatch = field
            assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), send())
        }
        mismatch = "hidden"
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE), send())
        assertTrue(client.markAnswerSeen(period, page.offlineCopy(), 10) { true } is PhoneControlResult.Failure)
        assertTrue(client.markAnswerSeen(period, page.copy(entries = emptyList()), 10) { true } is PhoneControlResult.Failure)
        assertEquals(8, operations.size)
        assertEquals(299990L, period.remainingMs(10))
    }

    @Test
    fun thinkingIsBoundedClosedAndNeverAnAnswer() {
        val thought = """{"kind":"thinking","seq":3,"text":"notes","truncated":false}"""
        val question = """{"kind":"message","seq":1,"role":"user","text":"ask","truncated":false}"""
        val body = wire.replace("\"entries\":[", "\"exchange_user\":$question,\"entries\":[$thought,")
            .replace("\"next_before\":0", "\"next_before\":3")
        val page = parsePhoneControlReply(body.toByteArray())
        assertTrue(page is PhoneControlReply.SessionPage)
        for (invalid in listOf(
            body.replace("\"v\":5", "\"v\":4"), body.replace("notes", "x".repeat(8193)),
            body.replace("\"answer_seq\":4", "\"answer_seq\":3"),
            body.replace("\"user\"", "\"assistant\""), body.replace("\"seq\":1", "\"seq\":3"),
            body.replace("\"notes\"", "\"notes\",\"role\":\"assistant\""),
            body.replace("\"notes\",\"truncated\":false", "\"notes\",\"truncated\":true"),
        )) assertTrue(parsePhoneControlReply(invalid.toByteArray()) is PhoneControlReply.Failure)
        val saved = encodePhoneOfflinePage(page as PhoneControlReply.SessionPage)
        assertEquals(page.offlineCopy(), parsePhoneOfflinePage(saved))
        assertTrue(parsePhoneControlReply(saved) is PhoneControlReply.Failure)
    }

}

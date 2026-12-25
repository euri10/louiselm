package dev.louiselm.capture

import android.content.Context
import java.security.MessageDigest
import java.security.Signature
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [PhoneControlPairingFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
class PhoneControlDiscoveryClientTest {
    private val context get() = RuntimeEnvironment.getApplication()
    private val enrolled = phoneControlWorkingKey()
    private val working = phoneControlWorkingKey()
    private val keys = object : TestPhoneControlKeyAccess() {
        override fun enrollmentPublicKey() = phoneControlPublicKey(enrolled.public)
        override fun publicKey() = phoneControlPublicKey(enrolled.public)
        override fun signingOperation() = Signature.getInstance("SHA256withECDSA").apply { initSign(enrolled.private) }
    }
    private val controller = "33".repeat(16)

    private fun readPeriod(): PhoneControlPeriod {
        context.getSharedPreferences("phone-control-v1", Context.MODE_PRIVATE).edit().clear().commit()
        context.getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE).edit().clear().commit()
        val config = requireNotNull(PairingStore(context).load())
        val grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(context).saveGrant(grant)
        return PhoneControlPeriod(grant, "22".repeat(16), working.private, 0, readOnly = true)
    }

    @Test
    fun signsScopedDiscoveryAndRejectsMismatchedRepliesAndLateDelivery() {
        val period = readPeriod()
        val grant = period.grant
        val otherController = "44".repeat(16)
        var mismatched = false
        var includeOther = false
        var next = ""
        var deliver = true
        var state = PhoneEditorState.RUNNING
        val transport: PhoneControlTransport = { _, _, body, _ ->
            val wire = body.getJSONObject("request")
            val action = wire.getInt("action")
            val id = wire.getString("operation_id")
            val request = PhoneControlRequest(grant.grantId, grant.revision, period.periodId, grant.receiverIdentity,
                wire.getString("controller_id"), wire.getString("subject_id"), phoneControlHex(wire.getString("payload")),
                id, wire.getLong("expected_revision"), wire.getInt("interaction") == 1, action)
            assertTrue(Signature.getInstance("SHA256withECDSA").run {
                initVerify(working.public); update(request.transcript()); verify(phoneControlHex(wire.getString("signature")))
            })
            if (action == 48) PhoneControlReply.ControllerList(id,
                if (state == PhoneEditorState.RUNNING) listOf(controller, otherController) else emptyList(),
                "", state, "ab".repeat(16))
            else PhoneControlReply.SessionList(if (mismatched) "66".repeat(16) else request.controllerId, id,
                if (request.controllerId == controller || includeOther)
                    listOf(PhoneControlSessionSummary("55".repeat(16), "same", "mock", "/work", "ready", false, nameTruncated = false))
                else emptyList(), next, 1, false, 1)
        }
        val client = PhoneControlClient(context, keys, transport)
        assertTrue(client.listControllers(period, 1) { deliver } is PhoneControlResult.Value)
        assertTrue(client.listSessions(period, 1, controller) { deliver } is PhoneControlResult.Value)
        next = "55".repeat(16)
        assertTrue(client.listSessions(period, 1, controller) { deliver } is PhoneControlResult.Value)
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED),
            client.listSessions(period, 1, controller, after = next) { deliver })
        next = ""
        fun scan(): PhoneSessionList {
            val browser = PhoneControlBrowser(client, period, true)
            repeat(20) {
                val result = browser.batch { deliver }
                assertTrue(result is PhoneControlResult.Value)
                (result as PhoneControlResult.Value).value?.let { return it }
            }
            error("scan did not finish")
        }
        val scoped = scan()
        assertEquals(listOf(PhoneControlTarget(controller, "55".repeat(16))), scoped.rows.map { it.target })
        includeOther = true
        val both = scan()
        assertEquals(listOf(controller, otherController), both.rows.map { it.target.controllerId })
        assertEquals(both.rows.first().target.subjectId, both.rows.last().target.subjectId)
        mismatched = true
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), client.listSessions(period, 1, controller) { deliver })
        assertEquals(PhoneSessionList(PhoneListState.STALE), scan())
        mismatched = false
        state = PhoneEditorState.UNKNOWN
        assertEquals(PhoneSessionList(PhoneListState.STALE), scan())
        state = PhoneEditorState.STOPPED
        assertEquals(PhoneSessionList(PhoneListState.STOPPED), scan())
        state = PhoneEditorState.RUNNING
        next = "55".repeat(16)
        assertEquals(PhoneSessionList(PhoneListState.STALE), scan())
        deliver = false
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE), client.listControllers(period, 1) { deliver })
        period.lock()
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED), client.listSessions(period, 1, controller) { true })
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED), client.listControllers(period, 1) { true })
    }

    @Test
    fun retriesRosterAndRevisionChangesAcrossBatchesAndDropsFailedOrUnstableScans() {
        val period = readPeriod()
        var rosterReads = 0
        var firstReads = 0
        var revision = 1L
        var stamp = "ab".repeat(16)
        var churn = false
        var drop = false
        val controllers = (1..51).map { "%032x".format(it) }
        val paged = PhoneControlClient(context, keys) { _, _, body, _ ->
            val wire = body.getJSONObject("request")
            val id = wire.getString("operation_id")
            val after = wire.getString("payload").take(32)
            val limit = wire.getString("payload").takeLast(2).toInt(16)
            assertEquals(50, limit)
            assertEquals(0, wire.getInt("interaction"))
            if (wire.getInt("action") == 48) {
                rosterReads++
                if (rosterReads == 2 || churn) stamp = "%032x".format(rosterReads)
                val page = controllers.filter { it > after }.take(limit)
                PhoneControlReply.ControllerList(id, page, if (page.size == 50) page.last() else "", PhoneEditorState.RUNNING, stamp)
            } else {
                assertEquals(49, wire.getInt("action"))
                val owner = wire.getString("controller_id")
                if (owner == controllers.first() && ++firstReads == 2) revision++
                val last = owner == controllers.last()
                if (last && drop) return@PhoneControlClient PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE)
                val row = PhoneControlSessionSummary("11".repeat(16), "revision $revision", "mock", "/work",
                    if (last) "error" else "ready", false, false)
                PhoneControlReply.SessionList(owner, id, listOf(row), "", revision, last, if (last) 2 else 1)
            }
        }
        fun complete(): PhoneSessionList {
            val browser = PhoneControlBrowser(paged, period, false)
            repeat(60) {
                val result = browser.batch { true } as PhoneControlResult.Value
                result.value?.let { return it }
            }
            error("scan did not finish")
        }
        val result = complete()
        assertEquals(PhoneListState.UNCHECKED, result.state)
        assertEquals(52, result.hiddenCount)
        assertEquals(51, result.rows.map { it.target }.toSet().size)
        assertEquals(controllers.last(), result.rows.first().target.controllerId)
        assertTrue(result.rows.all { it.summary.name == "revision 2" })
        assertEquals(7, rosterReads)
        drop = true
        assertEquals(PhoneSessionList(PhoneListState.STALE), complete())
        drop = false
        churn = true
        assertEquals(PhoneSessionList(PhoneListState.STALE), complete())
    }

    @Test
    fun rejectsCountChangesOnContinuationAndVerificationEvenWithTheSameRevision() {
        val period = readPeriod()
        for (changeAt in listOf(2, 3)) {
            var reads = 0
            val client = PhoneControlClient(context, keys) { _, _, body, _ ->
                val request = body.getJSONObject("request")
                val id = request.getString("operation_id")
                if (request.getInt("action") == 48) {
                    PhoneControlReply.ControllerList(id, listOf(controller), "", PhoneEditorState.RUNNING, "ab".repeat(16))
                } else {
                    val first = request.getString("payload").startsWith("00".repeat(16))
                    val subject = (if (first) "11" else "22").repeat(16)
                    val row = PhoneControlSessionSummary(subject, "card", "mock", "/work", "ready", false, false)
                    PhoneControlReply.SessionList(controller, id, listOf(row), if (first) subject else "", 1, false,
                        if (++reads < changeAt) 7 else 2)
                }
            }
            val result = PhoneControlBrowser(client, period, false).batch { true } as PhoneControlResult.Value
            val list = requireNotNull(result.value)
            assertEquals(2, list.hiddenCount)
            assertEquals(2, list.rows.size)
            assertEquals(changeAt + 3, reads)
        }
    }

    @Test
    fun restartsAfterAChangedContinuationOrFinalRosterAndSeparatesTransportFailure() {
        val period = readPeriod()
        var finalRosterReads = 0
        var pages = 0
        var offline = false
        val changing = PhoneControlClient(context, keys) { _, _, body, _ ->
            val wire = body.getJSONObject("request")
            val id = wire.getString("operation_id")
            if (offline) return@PhoneControlClient PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE, transportFailure = true)
            if (wire.getInt("action") == 48) {
                val version = if (++finalRosterReads <= 2) "ab" else "cd"
                PhoneControlReply.ControllerList(id, listOf(controller), "", PhoneEditorState.RUNNING, version.repeat(16))
            } else {
                val firstPage = wire.getString("payload").startsWith("00".repeat(16))
                val subject = (if (firstPage) "11" else "22").repeat(16)
                val version = if (++pages == 1) 1L else 2L
                val row = PhoneControlSessionSummary(subject, "scan $finalRosterReads", "mock", "/work", "ready", false, false)
                PhoneControlReply.SessionList(controller, id, listOf(row), if (firstPage) subject else "", version, false, 3)
            }
        }
        val browser = PhoneControlBrowser(changing, period, false)
        assertEquals(PhoneControlResult.Value(null), browser.batch { true })
        val fresh = requireNotNull((browser.batch { true } as PhoneControlResult.Value).value)
        assertEquals(3, fresh.hiddenCount)
        assertEquals(listOf("scan 4", "scan 4"), fresh.rows.map { it.summary.name })
        offline = true
        assertEquals(PhoneControlResult.Value(PhoneSessionList(PhoneListState.OFFLINE)),
            PhoneControlBrowser(changing, period, false).batch { true })
    }
}

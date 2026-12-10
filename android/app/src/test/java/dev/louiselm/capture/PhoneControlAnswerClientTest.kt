package dev.louiselm.capture

import android.content.Context
import java.io.File
import java.security.MessageDigest
import java.security.Signature
import javax.crypto.spec.SecretKeySpec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [PhoneControlPairingFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
class PhoneControlAnswerClientTest {
    @Test
    fun answerReservesSignedIdentityBeforeTransportAndRetainsLostReply() {
        val context = RuntimeEnvironment.getApplication()
        val snapshot = File(context.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        context.getSharedPreferences("phone-control-v1", Context.MODE_PRIVATE).edit().clear().commit()
        context.getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE).edit().clear().commit()
        val enrolled = phoneControlWorkingKey()
        val working = phoneControlWorkingKey()
        val freshWorking = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey() = phoneControlPublicKey(enrolled.public)
            override fun publicKey() = phoneControlPublicKey(enrolled.public)
            override fun signingOperation() = Signature.getInstance("SHA256withECDSA").apply { initSign(enrolled.private) }
        }
        val config = requireNotNull(PairingStore(context).load())
        val grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(context).saveGrant(grant)
        val period = PhoneControlPeriod(grant, "22".repeat(16), working.private, 0)
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val store = PendingPhoneActionStore(context, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        val target = PhoneControlTarget("33".repeat(16), "44".repeat(16))
        var answers = 0
        var reads = 0
        var mismatch = false
        val client = PhoneControlClient(context, keys) { _, path, body, maySend ->
            assertTrue(maySend())
            assertEquals("request", path)
            val wire = body.getJSONObject("request")
            val retained = store.pending().single()
            val action = wire.getInt("action")
            val interaction = action == 4
            assertEquals(if (interaction) period.periodId else "55".repeat(16), wire.getString("period_id"))
            val request = PhoneControlRequest(grant.grantId, grant.revision, wire.getString("period_id"), grant.receiverIdentity,
                target.controllerId, target.subjectId, phoneControlHex(wire.getString("payload")), wire.getString("operation_id"),
                wire.getLong("expected_revision"), interaction, action)
            assertTrue(Signature.getInstance("SHA256withECDSA").run {
                initVerify(if (interaction) working.public else freshWorking.public)
                update(request.transcript()); verify(phoneControlHex(wire.getString("signature")))
            })
            if (interaction) {
                answers++
                assertEquals(1, wire.getInt("interaction"))
                assertEquals(7L, wire.getLong("expected_revision"))
                assertEquals("01000000000000010202", wire.getString("payload"))
                assertEquals(wire.getString("operation_id"), retained.operationId)
                assertEquals(wire.getString("payload_hash"), retained.payloadHash)
                PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE)
            } else {
                reads++
                assertEquals(2, action)
                assertEquals(0, wire.getInt("interaction"))
                assertEquals("00" + retained.operationId, wire.getString("payload"))
                val evidence = "66".repeat(32)
                val record = PhoneActionRecord(retained.operationId, retained.receiverIdentity, retained.controllerId,
                    retained.subjectId, retained.action, if (mismatch) "ff".repeat(32) else retained.payloadHash,
                    retained.grantId, retained.grantRevision, retained.periodId, retained.expectedRevision, 1, 2,
                    PhoneActionState.ACCEPTED, evidence, evidence, "", "")
                PhoneControlReply.ActionHistory(wire.getString("operation_id"), record)
            }
        }
        val result = client.answerQuestion(period, target, 7, 258, 2, store, 100) { true }
        assertTrue(result is PhoneControlResult.Value)
        val attempt = (result as PhoneControlResult.Value).value
        assertEquals(PhoneControlOutcome.UNAVAILABLE, attempt.outcome)
        assertEquals(store.pending().single(), attempt.pending)
        assertEquals(1, answers)
        period.lock()
        val fresh = PhoneControlPeriod(grant, "55".repeat(16), freshWorking.private, 0)
        val reconciled = client.readActionHistory(fresh, attempt.pending, 100) { true }
        assertTrue(reconciled is PhoneControlResult.Value)
        assertEquals(PhoneActionState.ACCEPTED, (reconciled as PhoneControlResult.Value).value.state)
        mismatch = true
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED),
            client.readActionHistory(fresh, attempt.pending, 100) { true })
        assertEquals(2, reads)
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED),
            client.answerQuestion(period, target, 7, 258, 2, store, 100) { true })
        assertEquals(1, answers)
    }
}

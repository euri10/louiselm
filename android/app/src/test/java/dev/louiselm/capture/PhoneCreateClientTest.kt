package dev.louiselm.capture

import android.content.Context
import java.io.File
import java.security.MessageDigest
import java.security.Signature
import javax.crypto.spec.SecretKeySpec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [PhoneControlPairingFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
class PhoneCreateClientTest {
    @Test
    fun creationReservesTheSignedIdentityAndRejectsAReplyForAnotherSubject() {
        val context = RuntimeEnvironment.getApplication()
        val snapshot = File(context.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        context.getSharedPreferences("phone-control-v1", Context.MODE_PRIVATE).edit().clear().commit()
        context.getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE).edit().clear().commit()
        val enrolled = phoneControlWorkingKey()
        val working = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey() = phoneControlPublicKey(enrolled.public)
            override fun publicKey() = phoneControlPublicKey(enrolled.public)
            override fun signingOperation() = Signature.getInstance("SHA256withECDSA").apply { initSign(enrolled.private) }
        }
        val config = requireNotNull(PairingStore(context).load())
        val grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(context).saveGrant(grant)
        val period = PhoneControlPeriod(grant, "22".repeat(16), working.private, 0, sendSupported = true)
        val secret = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        var initialized = false
        val key = { create: Boolean -> if (create) initialized = true; if (initialized) secret else null }
        val store = PendingPhoneActionStore(context, key)
        val controller = "33".repeat(16)
        val project = "44".repeat(16)
        var calls = 0
        val client = PhoneControlClient(context, keys) { _, path, body, maySend ->
            calls++
            assertTrue(maySend())
            assertEquals("request", path)
            val wire = body.getJSONObject("request")
            assertEquals(51, wire.getInt("action"))
            assertEquals(1, wire.getInt("interaction"))
            assertEquals(0L, wire.getLong("expected_revision"))
            assertEquals(phoneControlHex(phoneControlCreatePayload(project, "mock")), wire.getString("payload"))
            val retained = store.pending().single { it.operationId == wire.getString("operation_id") }
            assertEquals(wire.getString("subject_id"), retained.subjectId)
            assertNotEquals("00".repeat(16), retained.subjectId)
            assertEquals(wire.getString("operation_id"), retained.operationId)
            val request = PhoneControlRequest(grant.grantId, grant.revision, period.periodId, grant.receiverIdentity,
                controller, retained.subjectId, phoneControlHex(wire.getString("payload")), retained.operationId, 0, true, 51)
            assertTrue(Signature.getInstance("SHA256withECDSA").run {
                initVerify(working.public); update(request.transcript()); verify(phoneControlHex(wire.getString("signature")))
            })
            val record = PhoneActionRecord(retained.operationId, grant.receiverIdentity, controller,
                if (calls == 1) "55".repeat(16) else retained.subjectId, 51, retained.payloadHash,
                grant.grantId, grant.revision, if (calls == 2) "ee".repeat(16) else retained.periodId, 0, 1, 2,
                PhoneActionState.ACCEPTED, "66".repeat(32),
                "66".repeat(32), "", "")
            PhoneControlReply.ActionHistory(retained.operationId, record)
        }
        val first = client.createSession(period, controller, project, "mock", store, 100) { true }
        assertTrue(first is PhoneControlResult.Value)
        assertEquals(PhoneControlOutcome.UNAVAILABLE, (first as PhoneControlResult.Value).value.outcome)
        assertEquals(store.pending(), PendingPhoneActionStore(context, key).pending())
        val second = client.createSession(period, controller, project, "mock", store, 100) { true }
        assertTrue(second is PhoneControlResult.Value)
        assertEquals(PhoneControlOutcome.UNAVAILABLE, (second as PhoneControlResult.Value).value.outcome)
        val third = client.createSession(period, controller, project, "mock", store, 100) { true }
        assertTrue(third is PhoneControlResult.Value)
        assertEquals(PhoneActionState.ACCEPTED, (third as PhoneControlResult.Value).value.record?.state)
        assertNotEquals(first.value.pending.subjectId, second.value.pending.subjectId)
        assertEquals(3, calls)
    }
}

package dev.louiselm.capture

import android.content.Context
import java.io.File
import java.io.IOException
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
class PhoneControlSendClientTest {
    @Test
    fun replacementStepsPersistAndSignTheirExactIdentities() {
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
        val store = PendingPhoneActionStore(context, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        val target = PhoneControlTarget("33".repeat(16), "44".repeat(16))
        val turn = "55".repeat(16)
        val entry = "66".repeat(16)
        val submitted = PhoneSubmittedDraft("aa".repeat(32), "bb".repeat(32))
        var original: String? = null
        val actions = mutableListOf<Int>()
        val client = PhoneControlClient(context, keys) { _, path, body, maySend ->
            assertTrue(maySend())
            assertEquals("request", path)
            val wire = body.getJSONObject("request")
            val action = wire.getInt("action")
            actions.add(action)
            val payload = if (action == 10) phoneControlReplacementPayload(turn, "reviewed text")
                else phoneControlReplacementDispatchPayload(turn, entry, requireNotNull(original))
            assertEquals(phoneControlHex(payload), wire.getString("payload"))
            assertEquals(if (action == 10) 1 else 0, wire.getInt("interaction"))
            val retained = store.pending().single { it.operationId == wire.getString("operation_id") }
            assertEquals(submitted, retained.draft)
            val request = PhoneControlRequest(grant.grantId, grant.revision, period.periodId, grant.receiverIdentity,
                target.controllerId, target.subjectId, payload, retained.operationId, 7, action == 10, action)
            assertTrue(Signature.getInstance("SHA256withECDSA").run {
                initVerify(working.public); update(request.transcript()); verify(phoneControlHex(wire.getString("signature")))
            })
            if (action == 11) throw IOException("fixture transport lost after reservation")
            PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE)
        }
        val first = client.stopAndSend(period, target, 7, turn, "reviewed text", store, 100, submitted) { true }
        assertTrue(first is PhoneControlResult.Value)
        val firstId = (first as PhoneControlResult.Value).value.pending.operationId
        original = firstId
        val dispatch = client.dispatchReplacement(period, target, 7, turn, entry, firstId, store, 100, submitted) { true }
        assertTrue(dispatch is PhoneControlResult.Value)
        val attempted = (dispatch as PhoneControlResult.Value).value
        assertEquals(PhoneControlOutcome.UNAVAILABLE, attempted.outcome)
        assertEquals(store.pending().single { it.action == 11 }, attempted.pending)
        assertEquals(listOf(10, 11), actions)
        period.lock()
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED),
            client.dispatchReplacement(period, target, 7, turn, entry, firstId, store, 100, submitted) { true })
        assertEquals(2, actions.size)
    }

    @Test
    fun sendPersistsSignedIdentityBeforeTransportAndKeepsUnsupportedUncertain() {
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
        val store = PendingPhoneActionStore(context, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        })
        val target = PhoneControlTarget("33".repeat(16), "44".repeat(16))
        var calls = 0
        val client = PhoneControlClient(context, keys) { _, path, body, maySend ->
            calls++
            assertTrue(maySend())
            assertEquals("request", path)
            val wire = body.getJSONObject("request")
            assertEquals(3, wire.getInt("action"))
            assertEquals(1, wire.getInt("interaction"))
            assertEquals(7L, wire.getLong("expected_revision"))
            assertEquals(phoneControlHex(phoneControlSendPayload("reviewed text")), wire.getString("payload"))
            val retained = store.pending().single()
            assertEquals(wire.getString("operation_id"), retained.operationId)
            assertEquals(wire.getString("payload_hash"), retained.payloadHash)
            val request = PhoneControlRequest(grant.grantId, grant.revision, period.periodId, grant.receiverIdentity,
                target.controllerId, target.subjectId, phoneControlHex(wire.getString("payload")), retained.operationId, 7, true, 3)
            assertTrue(Signature.getInstance("SHA256withECDSA").run {
                initVerify(working.public); update(request.transcript()); verify(phoneControlHex(wire.getString("signature")))
            })
            parsePhoneControlReply("""{"v":1,"type":"error","code":"unsupported"}""".toByteArray(Charsets.UTF_8))
        }
        val read = PhoneControlPeriod(grant, "11".repeat(16), phoneControlWorkingKey().private, 0,
            sendSupported = false, readOnly = true)
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.OUT_OF_SCOPE),
            client.sendPrompt(read, target, 7, "reviewed text", store, 100) { true })
        assertEquals(0, calls)
        assertTrue(!snapshot.exists())
        assertTrue(!initialized)
        val attempt = client.sendPrompt(period, target, 7, "reviewed text", store, 100) { true }
        assertTrue(attempt is PhoneControlResult.Value)
        val sent = (attempt as PhoneControlResult.Value).value
        assertEquals(PhoneControlOutcome.UNSUPPORTED, sent.outcome)
        assertEquals(store.pending().single(), sent.pending)
        assertEquals(1, calls)
        period.lock()
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED),
            client.sendPrompt(period, target, 7, "reviewed text", store, 100) { true })
        assertEquals(1, calls)
    }

    @Test
    fun failedReservationNeverTransmits() {
        val context = RuntimeEnvironment.getApplication()
        val snapshot = File(context.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        context.getSharedPreferences("phone-control-v1", Context.MODE_PRIVATE).edit().clear().commit()
        context.getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE).edit().clear().commit()
        val key = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey() = phoneControlPublicKey(key.public)
            override fun publicKey() = phoneControlPublicKey(key.public)
            override fun signingOperation() = Signature.getInstance("SHA256withECDSA").apply { initSign(key.private) }
        }
        val config = requireNotNull(PairingStore(context).load())
        val grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(context).saveGrant(grant)
        val period = PhoneControlPeriod(grant, "22".repeat(16), key.private, 0, sendSupported = true)
        val store = PendingPhoneActionStore(context, { SecretKeySpec(ByteArray(32), "AES") },
            syncFile = { throw IOException("failed") })
        var calls = 0
        val client = PhoneControlClient(context, keys) { _, _, _, _ -> calls++; PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE) }
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE),
            client.sendPrompt(period, PhoneControlTarget("33".repeat(16), "44".repeat(16)), 7, "text", store, 100) { true })
        assertEquals(0, calls)
    }

    @Test
    fun lockDuringReservationRetiresOnlyTheNeverTransmittedIdentity() =
        lockDuringReservation(failRollback = false)

    @Test
    fun failedUnsentRollbackKeepsIdentityAndPreventsTransmission() =
        lockDuringReservation(failRollback = true)

    private fun lockDuringReservation(failRollback: Boolean) {
        val context = RuntimeEnvironment.getApplication()
        val snapshot = File(context.noBackupFilesDir, "phone-action-pending-v1")
        assertTrue(!snapshot.exists() || snapshot.delete())
        context.getSharedPreferences("phone-control-v1", Context.MODE_PRIVATE).edit().clear().commit()
        context.getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE).edit().clear().commit()
        val key = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey() = phoneControlPublicKey(key.public)
            override fun publicKey() = phoneControlPublicKey(key.public)
            override fun signingOperation() = Signature.getInstance("SHA256withECDSA").apply { initSign(key.private) }
        }
        val config = requireNotNull(PairingStore(context).load())
        val grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(context).saveGrant(grant)
        val period = PhoneControlPeriod(grant, "22".repeat(16), key.private, 0, sendSupported = true)
        val secret = SecretKeySpec(ByteArray(32), "AES")
        var initialized = false
        var lockOnReserve = false
        var rollback = false
        val store = PendingPhoneActionStore(context, { create ->
            if (create) initialized = true
            if (initialized) secret else null
        }, syncFile = { descriptor ->
            descriptor.sync()
            if (lockOnReserve) {
                lockOnReserve = false
                period.lock()
                rollback = true
            } else if (rollback && failRollback) throw IOException("fixture rollback failed")
        })
        val old = PhoneControlRequest(grant.grantId, grant.revision, period.periodId, grant.receiverIdentity,
            "55".repeat(16), "66".repeat(16), phoneControlSendPayload("old unknown"), "88".repeat(16), 7, true, 3)
        assertEquals(PendingReservation.NEW, store.reserve(old))
        val earlier = store.pending().single()
        lockOnReserve = true
        var calls = 0
        val client = PhoneControlClient(context, keys) { _, _, _, _ -> calls++; PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE) }
        val result = client.sendPrompt(period, PhoneControlTarget("33".repeat(16), "44".repeat(16)),
            7, "text", store, 100) { true }
        assertEquals(0, calls)
        assertTrue(rollback)
        if (failRollback) {
            assertTrue(result is PhoneControlResult.Value)
            val attempt = (result as PhoneControlResult.Value).value
            assertEquals(PhoneControlOutcome.UNAVAILABLE, attempt.outcome)
            assertEquals(listOf(earlier, attempt.pending), store.pending())
        } else {
            assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE), result)
            assertEquals(listOf(earlier), store.pending())
        }
    }
}

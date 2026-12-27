package dev.louiselm.capture

import java.security.Signature
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PhoneControlPeriodTest {
    @Test
    fun readPeriodNeverSignsAnActingRequest() {
        val key = phoneControlWorkingKey()
        val grant = PhoneControlGrant("11".repeat(16), 1, "22".repeat(32), "33".repeat(32), "44".repeat(32), TEST_PHONE_READ_KEY_HASH)
        val period = PhoneControlPeriod(grant, "55".repeat(16), key.private, 0, false, readOnly = true)
        fun request(action: Int, payload: ByteArray, controller: String, subject: String, revision: Long) =
            PhoneControlRequest(grant.grantId, grant.revision, period.periodId, grant.receiverIdentity,
                controller, subject, payload, "88".repeat(16), revision, true, action)
        val controller = "66".repeat(16)
        val subject = "77".repeat(16)
        assertNotNull(period.sign(request(1, phoneControlReadPayload(0, 20), controller, subject, 0), 1))
        assertNull(period.sign(request(3, phoneControlSendPayload("test"), controller, subject, 1), 1))
        assertNotNull(period.sign(request(90, byteArrayOf(1) + ByteArray(16) { 5 }, "00".repeat(16), "00".repeat(16), 1), 1))
    }

    @Test
    fun signedReadsUseTheTemporaryKeyUntilLockOrExpiry() {
        val key = phoneControlWorkingKey()
        val grant = PhoneControlGrant("11".repeat(16), 2, "22".repeat(32), "33".repeat(32), "44".repeat(32), TEST_PHONE_READ_KEY_HASH)
        val period = PhoneControlPeriod(grant, "55".repeat(16), key.private, 1000)
        val request = PhoneControlRequest(grant.grantId, 2, "55".repeat(16), grant.receiverIdentity,
            "66".repeat(16), "77".repeat(16), phoneControlReadPayload(0, 20), "88".repeat(16), 0, true)
        val signature = requireNotNull(period.sign(request, 1001))
        assertTrue(Signature.getInstance("SHA256withECDSA").run {
            initVerify(key.public)
            update(request.transcript())
            verify(signature)
        })
        assertNotNull(period.sign(request, 300_999))
        assertNull(period.sign(request, 301_000))
        assertNull(period.sign(request, 1002)) // Expiry irreversibly discards the key.
    }

    @Test
    fun delayedActReplyDoesNotRenewFromDeliveryTime() {
        val key = phoneControlWorkingKey()
        val grant = PhoneControlGrant("11".repeat(16), 1, "22".repeat(32), "33".repeat(32), "44".repeat(32), TEST_PHONE_READ_KEY_HASH)
        val period = PhoneControlPeriod(grant, "55".repeat(16), key.private, 0)
        assertTrue(period.confirmInteraction(200_000, startedMs = 100_000))
        assertEquals(1L, period.remainingMs(399_999))
        assertEquals(0L, period.remainingMs(400_000))
    }

    @Test
    fun onlyConfirmedInteractionCanRefreshIdleAndNeverTheAbsoluteLimit() {
        val key = phoneControlWorkingKey()
        val grant = PhoneControlGrant("11".repeat(16), 1, "22".repeat(32), "33".repeat(32), "44".repeat(32), TEST_PHONE_READ_KEY_HASH)
        val period = PhoneControlPeriod(grant, "55".repeat(16), key.private, 0)
        repeat(13) { index -> assertTrue(period.confirmInteraction(index * 299_999L)) }
        assertTrue(period.isActive(3_599_999))
        assertEquals(false, period.confirmInteraction(3_600_000))
        assertEquals(false, period.isActive(1))
        val locked = PhoneControlPeriod(grant, "55".repeat(16), key.private, 0)
        locked.lock()
        assertEquals(false, locked.isActive(1))
    }
}

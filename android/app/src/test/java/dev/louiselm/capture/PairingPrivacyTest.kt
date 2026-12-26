package dev.louiselm.capture

import org.json.JSONObject
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PairingPrivacyTest {
    private val token = "FACEB00C".repeat(8)
    private val credential = "decafbad".repeat(8)
    private val digits = "04713926"
    private val receiver = "ab".repeat(32)
    private val pending = PhoneControlPending("11".repeat(16), digits, receiver, "22".repeat(32),
        "33".repeat(32), "44".repeat(32), 1_900_000_000_000)
    private val qr = JSONObject().put("v", 2).put("u", "https://laptop.example:7391")
        .put("i", receiver).put("t", token).put("e", System.currentTimeMillis() + 600000)

    private fun privateOutput(output: String) {
        assertFalse(listOf(token, credential, digits).any { it in output })
    }

    @Test
    fun pairingDebugAndExceptionReportsDoNotPrintBearers() {
        val offer = PairingOffer.parse(qr.toString())
        assertTrue(offer.token == token)
        val config = PairingConfig(offer.receiverUrl, receiver, "phone", credential)
        privateOutput(IllegalStateException("Pairing failed $offer $config").stackTraceToString())
        for (invalid in listOf(qr.toString().dropLast(2), qr.put("e", 1).toString())) {
            val failure = try {
                PairingOffer.parse(invalid)
                error("Unexpected acceptance")
            } catch (rejected: IllegalArgumentException) {
                rejected
            }
            privateOutput(failure.stackTraceToString())
        }
    }

    @Test
    fun approvalDebugAndRestartStateOmitTheComparison() {
        val offer = PhoneControlReply.Offer(pending.enrollmentId, digits, receiver, pending.expiresAtMs)
        val reply = PhoneControlReply.Pending(pending.enrollmentId, digits, pending.keyHash, pending.readKeyHash)
        val result = PhoneControlResult.Value(PhoneControlStatus.Pending(pending))
        privateOutput(IllegalStateException("Approval failed $offer $reply $result $pending").stackTraceToString())
        val app = RuntimeEnvironment.getApplication()
        PhoneControlStore(app).savePending(pending)
        privateOutput(app.getSharedPreferences("phone-control-v1", 0).all.toString())
        val restored = requireNotNull(PhoneControlStore(app).pending())
        assertNull(restored.matchingCode)
        assertTrue(restored == pending.copy(matchingCode = null))
    }
}

package dev.louiselm.capture

import java.security.KeyFactory
import java.security.Signature
import java.security.spec.X509EncodedKeySpec
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class PhoneControlAnswerWireTest {
    @Test
    fun closeVectorMatchesPayloadTranscriptAndSignature() {
        val original = JSONObject(requireNotNull(javaClass.getResourceAsStream("/phone-control-v1.json")).bufferedReader().use { it.readText() })
        val fixture = JSONObject(requireNotNull(javaClass.getResourceAsStream("/phone-control-close-v1.json")).bufferedReader().use { it.readText() })
        val fields = original.getJSONObject("request")
        val payload = byteArrayOf(1)
        val request = PhoneControlRequest(fields.getString("grant_id"), fields.getLong("grant_revision"), fields.getString("period_id"),
            fields.getString("receiver_identity"), fields.getString("controller_id"), fields.getString("subject_id"),
            payload, fields.getString("operation_id"), 1, true, action = 14)
        assertArrayEquals(phoneControlHex(fixture.getString("payload")), payload)
        assertArrayEquals(phoneControlHex(fixture.getString("transcript")), request.transcript())
        assertEquals(fixture.getString("payload_hash"), request.payloadHash)
        val key = original.getJSONObject("keys").getJSONObject("working")
        val publicKey = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(phoneControlHex(key.getString("spki"))))
        assertTrue(Signature.getInstance("SHA256withECDSA").run {
            initVerify(publicKey); update(request.transcript()); verify(phoneControlHex(fixture.getString("signature_der")))
        })
    }

    @Test
    fun sharedReceiverVectorMatchesPayloadTranscriptAndSignature() {
        val original = JSONObject(requireNotNull(javaClass.getResourceAsStream("/phone-control-v1.json")).bufferedReader().use { it.readText() })
        val fixture = JSONObject(requireNotNull(javaClass.getResourceAsStream("/phone-control-answer-v1.json")).bufferedReader().use { it.readText() })
        val fields = original.getJSONObject("request")
        val payload = phoneControlAnswerPayload(12, 2)
        val request = PhoneControlRequest(fields.getString("grant_id"), fields.getLong("grant_revision"), fields.getString("period_id"),
            fields.getString("receiver_identity"), fields.getString("controller_id"), fields.getString("subject_id"),
            payload, fields.getString("operation_id"), 1, true, action = 4)
        assertArrayEquals(phoneControlHex(fixture.getString("payload")), payload)
        assertArrayEquals(phoneControlHex(fixture.getString("transcript")), request.transcript())
        assertEquals(fixture.getString("payload_hash"), request.payloadHash)
        val key = original.getJSONObject("keys").getJSONObject("working")
        val publicKey = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(phoneControlHex(key.getString("spki"))))
        assertTrue(Signature.getInstance("SHA256withECDSA").run {
            initVerify(publicKey); update(request.transcript()); verify(phoneControlHex(fixture.getString("signature_der")))
        })
    }

    @Test
    fun answerBindsCurrentSequenceAndOneBasedOption() {
        val payload = phoneControlAnswerPayload(0x010203040506L, 2)
        assertArrayEquals(phoneControlHex("01000001020304050602"), payload)
        PhoneControlRequest("01".repeat(16), 1, "02".repeat(16), "03".repeat(32),
            "04".repeat(16), "05".repeat(16), payload, "06".repeat(16), 7, true, action = 4)
    }

    @Test
    fun structuredAnswerBindsExactReviewBytes() {
        val payload = phoneControlHex("02000000000000000c7b226f7574636f6d65223a22617070726f766564227d")
        val request = PhoneControlRequest("01".repeat(16), 1, "02".repeat(16), "03".repeat(32),
            "04".repeat(16), "05".repeat(16), payload, "06".repeat(16), 7, true, action = 4)
        assertEquals(phoneControlHex(java.security.MessageDigest.getInstance("SHA-256").digest(payload)), request.payloadHash)
    }

    @Test
    fun answerRejectsInvalidSequenceChoiceAndEnvelope() {
        for ((sequence, option) in listOf(0L to 1, 9_007_199_254_740_992L to 1, 1L to 0, 1L to 51)) {
            assertThrows(IllegalArgumentException::class.java) { phoneControlAnswerPayload(sequence, option) }
        }
        for ((revision, interaction) in listOf(0L to true, 1L to false)) {
            assertThrows(IllegalArgumentException::class.java) {
                PhoneControlRequest("01".repeat(16), 1, "02".repeat(16), "03".repeat(32),
                    "04".repeat(16), "05".repeat(16), phoneControlAnswerPayload(1, 1), "06".repeat(16),
                    revision, interaction, action = 4)
            }
        }
        for (payload in listOf(phoneControlHex("02000000000000000101"), phoneControlHex("01000000000000000100"))) {
            assertThrows(IllegalArgumentException::class.java) {
                PhoneControlRequest("01".repeat(16), 1, "02".repeat(16), "03".repeat(32),
                    "04".repeat(16), "05".repeat(16), payload, "06".repeat(16), 1, true, action = 4)
            }
        }
    }
}

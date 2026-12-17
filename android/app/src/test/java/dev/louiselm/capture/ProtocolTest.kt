package dev.louiselm.capture

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.assertThrows
import org.junit.Test
import org.json.JSONObject

class ProtocolTest {
    @Test
    fun promotionPendingIsReadOnlyBoundedRunScopedMetadata() {
        val payload = """{"generation":1,"items":[{
          "subject_kind":"run","subject_id":"11111111-2222-4333-8444-555555555555",
          "kind":"promotion_pending","source_operation_id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
          "created_at_ms":1,"eligible":true,"reason":"Saved result awaits review",
          "linked_run_id":null,"stage":null,"result_id":"saved-result-1"
        }]}"""
        val parsed = parseAttentionResponse(payload)
        assertTrue(parsed is AttentionFetch.Success)
        val item = (parsed as AttentionFetch.Success).snapshot.items.single()
        assertEquals("saved-result-1", item.resultId)
        for ((field, value) in listOf(
            "result_id" to "../source", "result_id" to "x".repeat(129),
            "result_id" to JSONObject.NULL, "subject_kind" to "session", "stage" to "candidate diff",
            "payload" to "source bytes",
        )) {
            val malformed = JSONObject(payload)
            malformed.getJSONArray("items").getJSONObject(0).put(field, value)
            assertTrue(parseAttentionResponse(malformed.toString()) is AttentionFetch.OperatorAction)
        }
    }

    @Test
    fun sessionNamesAreOptionalBoundedStringsAndCannotLabelOtherSubjects() {
        fun payload(name: Any?, subject: String = "session"): String {
            val value = JSONObject(invalidatedAttentionPayload)
            value.getJSONArray("items").getJSONObject(0)
                .put("session_name", name).put("subject_kind", subject)
            return value.toString()
        }
        for (name in listOf(null, JSONObject.NULL, "session-24", "Android <inbox> polish", "é".repeat(128))) {
            assertTrue(parseAttentionResponse(payload(name)) is AttentionFetch.Success)
        }
        for (name in listOf("", " ", "line\nbreak", "bad\u0085name", "bad\u2028name", "é".repeat(129), 42, true, JSONObject())) {
            assertTrue(parseAttentionResponse(payload(name)) is AttentionFetch.OperatorAction)
        }
        val supply = JSONObject(payload("session-24", "supply"))
        val supplyItem = supply.getJSONArray("items").getJSONObject(0)
            .put("subject_id", "1000")
            .put("kind", "skill_approval_pending")
            .put("reason", "Skill approval is pending")
            .put("code", "admission_required")
        assertTrue(parseAttentionResponse(supply.toString()) is AttentionFetch.OperatorAction)
        supplyItem.remove("session_name")
        assertTrue(parseAttentionResponse(supply.toString()) is AttentionFetch.Success)
    }

    @Test
    fun quarantinedAttentionSnapshotIsAccepted() {
        val result = parseAttentionResponse(invalidatedAttentionPayload.replace("evidence_invalidated", "quarantined"))
        assertTrue(result is AttentionFetch.Success)
        val item = (result as AttentionFetch.Success).snapshot.items.single()
        assertEquals("QUARANTINED", item.code?.name)
    }

    @Test
    fun invalidatedEvidenceSnapshotIsAcceptedButUnknownCodesAreRejected() {
        val result = parseAttentionResponse(invalidatedAttentionPayload)
        assertTrue(result is AttentionFetch.Success)
        val item = (result as AttentionFetch.Success).snapshot.items.single()
        assertEquals(AttentionKind.SKILL_UNVERIFIED, item.kind)
        assertEquals("EVIDENCE_INVALIDATED", item.code?.name)
        assertEquals(
            AttentionFetch.OperatorAction("receiver returned an invalid Attention inbox"),
            parseAttentionResponse(invalidatedAttentionPayload.replace("evidence_invalidated", "future_code")),
        )
    }

    @Test
    fun malformedPrivateResponsesBecomeOperatorActionWithoutRemoteText() {
        val malformed = listOf(
            "{", "{}", "{\"generation\":\"secret-invalid-value\",\"items\":[]}", "{\"generation\":-1,\"items\":[]}",
        )
        for (payload in malformed) {
            assertEquals(AttentionFetch.OperatorAction("receiver returned an invalid Attention inbox"), parseAttentionResponse(payload))
        }
        assertEquals(AttentionFetch.Success(AttentionSnapshot(0, emptyList())), parseAttentionResponse("{\"generation\":0,\"items\":[]}"))
    }

    @Test
    fun uploadStatusDistinguishesRetriesFromOwnerAttention() {
        assertEquals(UploadDisposition.SUCCESS, uploadDisposition(200))
        assertEquals(UploadDisposition.SUCCESS, uploadDisposition(201))
        assertEquals(UploadDisposition.TOO_LARGE, uploadDisposition(413))
        assertEquals(UploadDisposition.RETRY, uploadDisposition(408))
        assertEquals(UploadDisposition.RETRY, uploadDisposition(429))
        assertEquals(UploadDisposition.RETRY, uploadDisposition(503))
        assertEquals(UploadDisposition.OPERATOR_ACTION, uploadDisposition(401))
        assertEquals(UploadDisposition.OPERATOR_ACTION, uploadDisposition(400))
    }

    @Test
    fun pairingInputsRequireReceiverIdentityAndHttpsAuthority() {
        assertArrayEquals(ByteArray(32) { 0xaa.toByte() }, decodeSha256("aa".repeat(32)))
        assertNull(decodeSha256("aa"))
        assertNull(decodeSha256("z".repeat(64)))
        assertTrue(validReceiverUrl("https://192.0.2.1:7391"))
        assertFalse(validReceiverUrl("http://192.0.2.1:7391"))
        assertFalse(validReceiverUrl("https://user@192.0.2.1:7391"))
    }

    @Test
    fun receiverIdentityPinsThePublicKeyRatherThanCertificateBytes() {
        val publicKey = byteArrayOf(1, 2, 3)
        val identity = decodeSha256("039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81")

        assertTrue(matchesReceiverIdentity(identity!!, publicKey))
        assertFalse(matchesReceiverIdentity(identity, byteArrayOf(3, 2, 1)))
    }

    @Test
    fun pairingTransitionSeparatesFirstPairEndpointUpdateAndReceiverMigration() {
        assertEquals(PairingTransition.FIRST_PAIR, pairingTransition(null, "aa".repeat(32)))
        assertEquals(
            PairingTransition.ENDPOINT_UPDATE,
            pairingTransition("aa".repeat(32), "aa".repeat(32)),
        )
        assertEquals(
            PairingTransition.RECEIVER_MIGRATION,
            pairingTransition("aa".repeat(32), "bb".repeat(32)),
        )
    }

    @Test
    fun uploadEligibilityRequiresAnExplicitMatchingQueueOwner() {
        assertFalse(queueBelongsToReceiver(null, "aa".repeat(32)))
        assertTrue(queueBelongsToReceiver("aa".repeat(32), "aa".repeat(32)))
        assertFalse(queueBelongsToReceiver("bb".repeat(32), "aa".repeat(32)))
    }

    @Test
    fun attentionSnapshotAcceptsOnlyBoundedTypedFields() {
        val snapshot = AttentionSnapshot.parse(
            """
            {
              "generation": 4,
              "items": [{
                "subject_kind": "session",
                "subject_id": "agent/session-1",
                "kind": "permission_required",
                "source_operation_id": "11111111-2222-4333-8444-555555555555",
                "created_at_ms": 123,
                "eligible": true,
                "reason": "Permission is required",
                "linked_run_id": "11111111-2222-4333-8444-555555555555",
                "stage": "review/execute"
              }, {
                "subject_kind": "run",
                "subject_id": "11111111-2222-4333-8444-555555555555",
                "kind": "skill_approval_pending",
                "source_operation_id": "22222222-3333-4444-8555-666666666666",
                "created_at_ms": 124,
                "eligible": true,
                "reason": "Skill approval is pending",
                "linked_run_id": null,
                "stage": null,
                "code": "admission_required"
              }, {
                "subject_kind": "session",
                "subject_id": "session-2",
                "kind": "skill_unverified",
                "source_operation_id": "33333333-4444-4555-8666-777777777777",
                "created_at_ms": 125,
                "eligible": true,
                "reason": "Skill supply is unverified",
                "linked_run_id": "11111111-2222-4333-8444-555555555555",
                "stage": null,
                "code": "witness_missing"
              }]
            }
            """.trimIndent(),
        )

        assertEquals(4, snapshot.generation)
        assertEquals(AttentionKind.PERMISSION_REQUIRED, snapshot.items[0].kind)
        assertEquals("Permission is required", snapshot.items[0].kind.reason)
        assertEquals("review/execute", snapshot.items[0].stage)
        assertEquals(AttentionKind.SKILL_APPROVAL_PENDING, snapshot.items[1].kind)
        assertEquals(AttentionCode.ADMISSION_REQUIRED, snapshot.items[1].code)
        assertEquals(AttentionKind.SKILL_UNVERIFIED, snapshot.items[2].kind)
        assertEquals(AttentionCode.WITNESS_MISSING, snapshot.items[2].code)
    }

    @Test
    fun stoppedStatusIsAcceptedOnlyForSessionTurnReady() {
        val item = org.json.JSONObject()
            .put("subject_kind", "session")
            .put("subject_id", "session-1")
            .put("kind", "turn_ready")
            .put("source_operation_id", "11111111-2222-4333-8444-555555555555")
            .put("created_at_ms", 123)
            .put("eligible", true)
            .put("reason", "Agent turn is ready")
            .put("stopped", true)
        val snapshot = org.json.JSONObject().put("generation", 1).put("items", org.json.JSONArray().put(item))
        assertTrue(AttentionSnapshot.parse(snapshot.toString()).items.single().stopped)
        item.remove("stopped")
        assertFalse(AttentionSnapshot.parse(snapshot.toString()).items.single().stopped)
        item.put("stopped", "true")
        assertThrows(IllegalArgumentException::class.java) { AttentionSnapshot.parse(snapshot.toString()) }
        item.put("stopped", true).put("kind", "permission_required").put("reason", "Permission is required")
        assertThrows(IllegalArgumentException::class.java) { AttentionSnapshot.parse(snapshot.toString()) }
    }

    @Test
    fun attentionSnapshotRejectsUnknownFieldsAndMalformedIdentifiers() {
        val unknown = """
            {"generation":0,"items":[],"message":"do something"}
        """.trimIndent()
        assertThrows(IllegalArgumentException::class.java) { AttentionSnapshot.parse(unknown) }

        val malformed = """
            {
              "generation": 1,
              "items": [{
                "subject_kind": "run",
                "subject_id": "not-a-uuid",
                "kind": "run_parked",
                "source_operation_id": "11111111-2222-4333-8444-555555555555",
                "created_at_ms": 123,
                "eligible": false,
                "reason": "Run is Parked",
                "linked_run_id": null,
                "stage": null
              }]
            }
        """.trimIndent()
        assertThrows(IllegalArgumentException::class.java) { AttentionSnapshot.parse(malformed) }

        val hostileSkillCode = """
            {
              "generation": 1,
              "items": [{
                "subject_kind": "session",
                "subject_id": "session-1",
                "kind": "skill_unverified",
                "source_operation_id": "11111111-2222-4333-8444-555555555555",
                "created_at_ms": 123,
                "eligible": false,
                "reason": "Skill supply is unverified",
                "linked_run_id": null,
                "stage": null,
                "code": "/home/operator/.ssh/id_ed25519"
              }]
            }
        """.trimIndent()
        assertThrows(IllegalArgumentException::class.java) { AttentionSnapshot.parse(hostileSkillCode) }
    }
}

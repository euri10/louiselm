package dev.louiselm.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class PhoneControlReplyTest {
    private fun parse(value: String) = parsePhoneControlReply(value.toByteArray(Charsets.UTF_8))

    @Test
    fun enrollmentDecisionsAreClosedAndVersioned() {
        val final = """{"v":2,"type":"enrollment_ended","enrollment_id":"${"01".repeat(16)}","reason":"refused"}"""
        for (reason in listOf("refused", "expired", "cancelled")) {
            assertTrue(parse(final.replace("refused", reason)) !is PhoneControlReply.Failure)
        }
        assertTrue(parse(final.replace("refused", "approved")) is PhoneControlReply.Failure)
        assertTrue(parse(final.replace(":2,", ":1,")) is PhoneControlReply.Failure)
        assertTrue(parse(final.dropLast(1) + ""","device":"other"}""") is PhoneControlReply.Failure)
    }

    @Test
    fun enrollmentApprovalRequiresBothDistinctKeyHashes() {
        val old = """{"v":1,"type":"enrollment_granted","enrollment_id":"${"01".repeat(16)}","grant_id":"${"02".repeat(16)}","grant_revision":2,"enrolled_key_hash":"${"03".repeat(32)}","receiver_identity":"${"04".repeat(32)}"}"""
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED), parse(old))
        val both = old.dropLast(1) + ""","read_key_hash":"$TEST_PHONE_READ_KEY_HASH"}"""
        assertEquals(PhoneControlReply.Granted("01".repeat(16), "02".repeat(16), 2,
            "03".repeat(32), "04".repeat(32), TEST_PHONE_READ_KEY_HASH), parse(both))
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED), parse(both.replace(TEST_PHONE_READ_KEY_HASH, "03".repeat(32))))
    }
    @Test
    fun stoppedAttentionDismissalReplyIsClosedAndCorrelated() {
        val value = """{"v":1,"type":"attention_dismissed","request_id":"${"01".repeat(16)}","generation":43,"dismissed":2}"""
        assertEquals(PhoneControlReply.AttentionDismissed("01".repeat(16), 43, 2), parse(value))
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED),
            parse(value.replace("\"dismissed\":2", "\"dismissed\":2,\"unexpected\":true")))
    }

    @Test
    fun recordedAttentionRepliesContainOnlyBoundedTypedResults() {
        val value = """{"v":1,"type":"attention_recorded_results","request_id":"${"01".repeat(16)}","generation":42,
            "items":[{"subject_id":"11111111-2222-4333-8444-555555555555",
            "source_operation_id":"8ffc0e0c-2d0b-41c2-acc5-3adb34f2efce",
            "connection_id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","agent":"codex",
            "evidence_digest":"${"02".repeat(32)}","text":"Final answer."}]}"""
        assertTrue(parse(value) !is PhoneControlReply.Failure)
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED),
            parse(value.replace("\"agent\":\"codex\"", "\"agent\":\"codex\",\"unexpected\":true")))
        val seen = """{"v":1,"type":"attention_seen","request_id":"${"04".repeat(16)}","generation":43,"cleared":1}"""
        assertTrue(parse(seen) !is PhoneControlReply.Failure)
    }

    @Test
    fun closedRepliesPreserveTypedFailuresAndRejectAmbiguousJson() {
        val offer = """{"v":1,"type":"enrollment_offer","enrollment_id":"00112233445566778899aabbccddeeff","matching_code":"00123456","receiver_identity":"${"01".repeat(32)}","expires_at_ms":123}"""
        val parsed = parse(offer)
        assertTrue(parsed is PhoneControlReply.Offer)
        assertEquals("00123456", (parsed as PhoneControlReply.Offer).matchingCode)
        for (bad in listOf(
            offer.replace("\"v\":1", "\"v\":1,\"v\":1"),
            offer.replace("\"v\":1", "\"v\":1.0"),
            offer.replace("\"v\":1", "\"v\":1e0"),
            offer.dropLast(1) + ",\"unknown\":0}",
            offer + " {}",
            offer.replace("00123456", "123456"),
            offer.replace("00112233445566778899aabbccddeeff", "00112233445566778899AABBCCDDEEFF"),
        )) {
            assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED), parse(bad))
        }
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.EXPIRED), parse("""{"v":1,"type":"error","code":"expired"}"""))
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE), parse("""{"v":1,"type":"error","code":"unavailable"}"""))
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED),
            parse("""{"v":1,"type":"error","code":"unavailable","not_transmitted":true}"""))
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.UNSUPPORTED), parse("""{"v":2,"type":"error","code":"expired"}"""))
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.UNSUPPORTED), parse("""{"v":1,"type":"error","code":"new_code"}"""))
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED), parsePhoneControlReply(byteArrayOf(0xff.toByte())))
    }

    @Test
    fun deniedToolSurvivesSavingAndRejectsContradictoryOrUnknownFacts() {
        val data = requireNotNull(javaClass.getResource("/phone-tool-denied.json")).readText()
        fun page(tool: org.json.JSONObject) = parse(factsPage().put("entries", org.json.JSONArray().put(tool)).toString())
        val tool = org.json.JSONObject(data)
        val live = page(tool) as PhoneControlReply.SessionPage
        val copy = encodePhoneOfflinePage(live)
        val saved = org.json.JSONObject(copy.toString(Charsets.UTF_8)).getJSONArray("entries").getJSONObject(0)
        assertEquals("denied", saved.getString("outcome"))
        assertEquals("Permission rule", saved.getString("reason"))
        assertEquals(live.offlineCopy(), parsePhoneOfflinePage(copy))
        for ((key, value) in listOf("status" to "completed", "outcome" to "unknown", "outcome" to null,
            "reason" to null, "reason" to " ", "reason" to "x\ny", "reason" to "x".repeat(74))) {
            assertTrue(page(org.json.JSONObject(data).put(key, value)) is PhoneControlReply.Failure)
        }
        tool.remove("outcome")
        tool.remove("reason")
        assertTrue(page(tool) is PhoneControlReply.SessionPage)
    }

    @Test
    fun sessionPagesAcceptClosedEntriesAndRejectAmbiguousContent() {
        val page = """{"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":"${"01".repeat(16)}","subject_id":"${"02".repeat(16)}","operation_id":"${"03".repeat(16)}","revision":1,"status":"ready","entries":[{"kind":"message","seq":1,"role":"assistant","text":"hello","truncated":false},{"kind":"question","seq":2,"request_id":"q","question":"choose","options":[{"label":"yes","description":"","preview":""}],"mode":"default","multi_select":false,"truncated":false}],"next_before":0,"complete":false,"source":{"replay":"unverified","archive":"unavailable","redaction":"present","missing":true,"truncated":false}}"""
        val parsed = parse(page)
        assertTrue(parsed is PhoneControlReply.SessionPage)
        assertEquals(2, (parsed as PhoneControlReply.SessionPage).entries.size)
        assertEquals(PhoneHistorySource("unverified", "unavailable", "present", true, false), parsed.source)
        val emptyPage = page.replace(Regex("\\\"entries\\\":\\[.*?\\],\\\"next_before\\\":0"), "\"entries\":[],\"next_before\":5")
        assertTrue(parse(emptyPage) is PhoneControlReply.SessionPage)
        val tool = """{"kind":"tool","seq":6,"id":"t","title":"Read","status":"cancelled","content":"","truncated":false}"""
        val withTool = emptyPage.replace("[]", "[$tool]")
        val entry = (parse(withTool) as PhoneControlReply.SessionPage).entries.single()
        assertEquals("cancelled", (entry as PhoneControlEntry.Tool).status)
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.UNSUPPORTED), parse(withTool.replace("cancelled", "bogus")))
        for (bad in listOf(
            page.replace("\"seq\":2", "\"seq\":1"),
            page.replace("\"role\":\"assistant\"", "\"role\":\"system\""),
            page.replace("\"text\":\"hello\"", "\"text\":\"hello\",\"text\":\"other\""),
            page.replace("\"multi_select\":false", "\"multi_select\":false,\"extra\":true"),
            page.replace("\"status\":\"ready\"", "\"status\":\"disposed\""),
            page.replace("\"redaction\":\"present\"", "\"redaction\":\"hidden\""),
            page.replace("\"missing\":true", "\"missing\":true,\"private\":true"),
            page.replace("\"complete\":false", "\"complete\":true"),
        )) {
            assertTrue(parse(bad) is PhoneControlReply.Failure)
        }
    }

    @Test
    fun usageLimitPagePreservesOnlyAValidResetTimestamp() {
        val page = """{"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":"${"01".repeat(16)}","subject_id":"${"02".repeat(16)}","operation_id":"${"03".repeat(16)}","revision":1,"status":"error","failure":"usage_limit","failure_resets_at":4102444800,"entries":[],"next_before":0,"complete":true,"source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}}"""
        assertEquals(4102444800L, (parse(page) as PhoneControlReply.SessionPage).failureResetsAt)
        assertTrue(parse(page.replace("4102444800", "0")) is PhoneControlReply.Failure)
        assertTrue(parse(page.replace("usage_limit", "error")) is PhoneControlReply.Failure)
        assertTrue(parse(page.replace(",\"failure_resets_at\":4102444800", "")) is PhoneControlReply.SessionPage)
    }

    @Test
    fun activeStopTargetIsBoundedAndNeverAttachedToAnIdleSession() {
        val page = """{"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":"${"01".repeat(16)}","subject_id":"${"02".repeat(16)}","operation_id":"${"03".repeat(16)}","revision":1,"status":"running","stop_turn_id":"${"ab".repeat(16)}","entries":[],"next_before":0,"complete":true,"source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}}"""
        assertEquals("ab".repeat(16), (parse(page) as PhoneControlReply.SessionPage).stopTurnId)
        assertTrue(parse(page.replace("\"status\":\"running\"", "\"status\":\"ready\"")) is PhoneControlReply.Failure)
        assertTrue(parse(page.replace("ab".repeat(16), "bad")) is PhoneControlReply.Failure)
    }

    @Test
    fun queueRetainsAnExactUnknownStopWithoutTreatingItAsAcknowledged() {
        val page = """{"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":"${"01".repeat(16)}","subject_id":"${"02".repeat(16)}","operation_id":"${"03".repeat(16)}","revision":1,"status":"ready","queue":{"revision":2,"paused":true,"uncertain":false,"entries":[],"stop":{"target_turn_id":"${"ab".repeat(16)}","status":"unknown"}},"entries":[],"next_before":0,"complete":true,"source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}}"""
        val queue = (parse(page) as PhoneControlReply.SessionPage).queue
        assertEquals(PhoneQueueStop("ab".repeat(16), "unknown"), queue?.stop)
        assertTrue(parse(page.replace("\"unknown\"}", "\"done\"}")) is PhoneControlReply.Failure)
    }

    @Test
    fun phoneReplacementCarriesBothExactOwnerIdentities() {
        val page = """{"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":"${"01".repeat(16)}","subject_id":"${"02".repeat(16)}","operation_id":"${"03".repeat(16)}","revision":1,"status":"ready","queue":{"revision":2,"paused":true,"uncertain":false,"entries":[],"replacement":{"entry":{"id":"${"04".repeat(16)}","text":"replacement","truncated":false},"status":"acknowledged","cancellation":"acknowledged","target_turn_id":"${"ab".repeat(16)}","phone_operation_id":"${"cd".repeat(16)}"}},"entries":[],"next_before":0,"complete":true,"source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}}"""
        val replacement = requireNotNull((parse(page) as PhoneControlReply.SessionPage).queue?.replacement)
        assertEquals("ab".repeat(16), replacement.targetTurnId)
        assertEquals("cd".repeat(16), replacement.phoneOperationId)
        assertTrue(parse(page.replace(",\"phone_operation_id\":\"${"cd".repeat(16)}\"", "")) is PhoneControlReply.Failure)
    }

    @Test
    fun excludedOperationNeedsAnExactProof() {
        val response = """{"v":2,"type":"action_excluded","request_id":"${"01".repeat(16)}","operation_id":"${"02".repeat(16)}","receiver_identity":"${"03".repeat(32)}","at_ms":10,"evidence":"${"04".repeat(32)}"}"""
        assertTrue(parse(response) !is PhoneControlReply.Failure)
        assertTrue(parse(response.replace("04".repeat(32), "")) is PhoneControlReply.Failure)
        assertTrue(parse(response.replace("02".repeat(16), "")) is PhoneControlReply.Failure)
    }

    @Test
    fun queueAdmissionIsDistinctFromAgentCompletion() {
        val evidence = "05".repeat(32)
        val response = """{"v":2,"type":"action_history","request_id":"${"01".repeat(16)}","record":{"operation_id":"${"01".repeat(16)}","receiver_identity":"${"02".repeat(32)}","controller_id":"${"03".repeat(16)}","subject_id":"${"04".repeat(16)}","action":3,"payload_hash":"${"06".repeat(32)}","grant_id":"${"07".repeat(16)}","grant_revision":1,"period_id":"${"09".repeat(16)}","expected_revision":2,"recorded_at_ms":1,"updated_at_ms":2,"state":"queued","evidence":"$evidence","accepted_evidence":"$evidence","dispatched_evidence":"","completed_evidence":""}}"""
        assertEquals(PhoneActionState.QUEUED, (parse(response) as PhoneControlReply.ActionHistory).record.state)
        assertTrue(parse(response.replace("\"action\":3", "\"action\":10")) is PhoneControlReply.Failure)
    }

    @Test
    fun removedQueueEntryKeepsAdmissionEvidenceWithoutClaimingDispatch() {
        val admitted = "05".repeat(32)
        val removed = "06".repeat(32)
        val response = """{"v":2,"type":"action_history","request_id":"${"01".repeat(16)}","record":{"operation_id":"${"01".repeat(16)}","receiver_identity":"${"02".repeat(32)}","controller_id":"${"03".repeat(16)}","subject_id":"${"04".repeat(16)}","action":3,"payload_hash":"${"07".repeat(32)}","grant_id":"${"08".repeat(16)}","grant_revision":1,"period_id":"${"09".repeat(16)}","expected_revision":2,"recorded_at_ms":1,"updated_at_ms":2,"state":"removed","evidence":"$removed","accepted_evidence":"$admitted","dispatched_evidence":"","completed_evidence":""}}"""
        val interrupted = response.replace("removed", "interrupted")
            .replace("\"dispatched_evidence\":\"\"", "\"dispatched_evidence\":\"$removed\"")
        assertEquals(PhoneActionState.INTERRUPTED, (parse(interrupted) as PhoneControlReply.ActionHistory).record.state)
        assertTrue(parse(response.replace("removed", "interrupted")) is PhoneControlReply.Failure)
        assertTrue(parse(interrupted.replace("\"action\":3", "\"action\":10")) is PhoneControlReply.Failure)
        assertEquals("REMOVED", (parse(response) as PhoneControlReply.ActionHistory).record.state.name)
        assertTrue(parse(response.replace("\"action\":3", "\"action\":4")) is PhoneControlReply.Failure)
        assertTrue(parse(response.replace("\"dispatched_evidence\":\"\"", "\"dispatched_evidence\":\"$removed\"")) is PhoneControlReply.Failure)
        assertTrue(parse(response.replace("\"accepted_evidence\":\"$admitted\"", "\"accepted_evidence\":\"\"")) is PhoneControlReply.Failure)
    }

    @Test
    fun retainedReplacementDispatchKeepsItsOriginalOperationAndTarget() {
        val target = "11".repeat(16)
        val entry = "22".repeat(16)
        val original = "33".repeat(16)
        val hash = phoneControlHex(java.security.MessageDigest.getInstance("SHA-256")
            .digest(phoneControlReplacementDispatchPayload(target, entry, original)))
        val evidence = "05".repeat(32)
        val response = """{"v":2,"type":"action_history","request_id":"${"01".repeat(16)}","record":{"operation_id":"${"01".repeat(16)}","receiver_identity":"${"02".repeat(32)}","controller_id":"${"03".repeat(16)}","subject_id":"${"04".repeat(16)}","action":11,"payload_hash":"$hash","grant_id":"${"07".repeat(16)}","grant_revision":1,"period_id":"${"09".repeat(16)}","expected_revision":2,"recorded_at_ms":1,"updated_at_ms":2,"state":"dispatched","evidence":"$evidence","accepted_evidence":"","dispatched_evidence":"$evidence","completed_evidence":"","replacement":{"target_turn_id":"$target","entry_id":"$entry","original_operation_id":"$original"}}}"""
        val interrupted = response.replace("\"state\":\"dispatched\"", "\"state\":\"interrupted\"")
        assertEquals(PhoneActionState.INTERRUPTED, (parse(interrupted) as PhoneControlReply.ActionHistory).record.state)
        assertTrue(parse(interrupted.replace("\"dispatched_evidence\":\"$evidence\"", "\"dispatched_evidence\":\"\"")) is PhoneControlReply.Failure)
        assertTrue(parse(interrupted.replace("\"completed_evidence\":\"\"", "\"completed_evidence\":\"$evidence\"")) is PhoneControlReply.Failure)
        val link = requireNotNull((parse(response) as PhoneControlReply.ActionHistory).record.replacement)
        assertEquals(target, link.targetTurnId)
        assertEquals(entry, link.entryId)
        assertEquals(original, link.originalOperationId)
        assertTrue(parse(response.replace(original, "44".repeat(16))) is PhoneControlReply.Failure)
        assertTrue(parse(response.replace(",\"entry_id\":\"$entry\"", "")) is PhoneControlReply.Failure)
        assertTrue(parse(response.replace("\"action\":11", "\"action\":3")) is PhoneControlReply.Failure)
    }
}

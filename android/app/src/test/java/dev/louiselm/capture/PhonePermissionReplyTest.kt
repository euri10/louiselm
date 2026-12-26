package dev.louiselm.capture

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class PhonePermissionReplyTest {
    private val page = """{"v":5,"type":"session_page","limits":{"status":"unknown"},"controller_id":"${"01".repeat(16)}","subject_id":"${"02".repeat(16)}","operation_id":"${"03".repeat(16)}","revision":1,"status":"waiting_permission","entries":[],"next_before":0,"complete":true,"source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false},"current_permission":{"kind":"other","title":"Edit file","options":["Allow once","Reject"],"incomplete":false}}"""
    private fun parse(value: String) = parsePhoneControlReply(value.toByteArray(Charsets.UTF_8))

    @Test
    fun onlyCompleteCurrentFactsCanBeDisplayedAndNeverSaved() {
        val live = parse(factsPage().toString()) as PhoneControlReply.SessionPage
        val saved = encodePhoneOfflinePage(live).toString(Charsets.UTF_8)
        for (field in listOf("permission", "command", "reason", "limits", "context")) {
            assertFalse(saved.contains("\"$field\""))
        }
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.UNSUPPORTED), parse(factsPage().put("v", 4).toString()))
        assertTrue(parse(factsPage().put("project_path", "relative").toString()) is PhoneControlReply.Failure)
        for ((key, value) in listOf("size" to 0, "percent" to 101, "stale" to 1, "extra" to false)) {
            val bad = factsPage()
            bad.getJSONObject("context").put(key, value)
            assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED), parse(bad.toString()))
        }
        for ((key, value) in listOf("kind" to "other", "command" to null, "command" to "[]",
            "command" to "[1]", "command" to "[\" \"]", "command" to "[\"a\"][]", "reason" to "x".repeat(8193))) {
            val bad = factsPage()
            bad.getJSONObject("current_permission").put(key, value)
            assertTrue(parse(bad.toString()) is PhoneControlReply.Failure)
        }
        for (status in listOf("unsupported", "unavailable", "unknown", "unlimited", "stale", "loading")) {
            val sample = factsPage().put("limits", JSONObject().put("status", status))
            assertTrue(parse(sample.toString()) is PhoneControlReply.SessionPage)
            sample.getJSONObject("limits").put("summary", "x".repeat(2049))
            assertTrue(parse(sample.toString()) is PhoneControlReply.Failure)
        }
    }

    @Test
    fun liveActionAvailabilityIsBooleanAndNeverSaved() {
        val available = page.replaceFirst("{", """{"operate_sessions":true,""")
        val live = parse(available) as PhoneControlReply.SessionPage
        assertFalse(encodePhoneOfflinePage(live).toString(Charsets.UTF_8).contains("operate_sessions"))
        assertTrue(parse(available.replaceFirst("true", "1")) is PhoneControlReply.Failure)
    }

    @Test
    fun currentPermissionIsBoundedAndNeverSavedAsCurrent() {
        val live = parse(page) as PhoneControlReply.SessionPage
        assertEquals("Edit file", live.currentPermission?.title)
        assertEquals(listOf("Allow once", "Reject"), live.currentPermission?.options)
        val saved = encodePhoneOfflinePage(live)
        assertFalse(saved.toString(Charsets.UTF_8).contains("current_permission"))
        assertEquals(null, (requireNotNull(parsePhoneOfflinePage(saved))).currentPermission)
        for (bad in listOf(
            page.replace("\"status\":\"waiting_permission\"", "\"status\":\"ready\""),
            page.replace("\"incomplete\":false", "\"incomplete\":false,\"raw_input\":{}"),
            page.replace("\"Edit file\"", "\"${"x".repeat(8193)}\""),
            page.replace("\"incomplete\":false", "\"incomplete\":true"),
            page.replace("[\"Allow once\",\"Reject\"]", "[${List(51) { "\"x\"" }.joinToString(",")} ]"),
        )) assertTrue(parse(bad) is PhoneControlReply.Failure)
    }
}

internal fun sharedFacts() = JSONObject(requireNotNull(PhonePermissionReplyTest::class.java
    .getResourceAsStream("/phone-session-facts.json")).bufferedReader().use { it.readText() })

internal fun factsPage(): JSONObject {
    val facts = sharedFacts()
    return JSONObject("""{"v":5,"type":"session_page","controller_id":"01010101010101010101010101010101","subject_id":"02020202020202020202020202020202","operation_id":"03030303030303030303030303030303","revision":1,"status":"waiting_permission","entries":[],"next_before":0,"complete":true,"source":{"replay":"not_applicable","archive":"unavailable","redaction":"unknown","missing":false,"truncated":false}}""")
        .put("current_permission", facts.getJSONObject("permission"))
        .put("context", facts.getJSONObject("context")).put("limits", facts.getJSONObject("limits"))
}

package dev.louiselm.capture

import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class PhoneControlDiscoveryReplyTest {
    private fun parse(text: String) = parsePhoneControlReply(text.toByteArray(Charsets.UTF_8))

    private fun examples() = JSONArray(requireNotNull(javaClass.getResourceAsStream("/controller-list-v2.json"))
        .bufferedReader().use { it.readText() })

    @Test
    fun acceptsOnlyClosedConsistentRosterPages() {
        val pages = examples()
        val running = pages.getJSONObject(1)
        val stopped = pages.getJSONObject(2)
        for (index in 0 until pages.length()) {
            val page = pages.getJSONObject(index)
            val reply = parse(page.toString()) as PhoneControlReply.ControllerList
            assertEquals(page.getString("editor_state"), reply.editorState.name.lowercase())
            assertEquals(page.getString("roster_stamp"), reply.rosterStamp)
        }
        val malformed = PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED)
        assertEquals(malformed, parse(running.put("editor_state", "stopped").toString()))
        assertEquals(malformed, parse(stopped.put("editor_state", "running").toString()))
        assertEquals(malformed, parse(stopped.put("editor_state", "unknown").put("extra", true).toString()))
        assertEquals(malformed, parse(examples().getJSONObject(0).put("next_after", "11".repeat(16)).toString()))
        assertEquals(malformed, parse(examples().getJSONObject(1).put("editor_state", "unknown").toString()))
        for (stamp in listOf("", "00".repeat(16), "FF".repeat(16), "12".repeat(15))) {
            assertEquals(malformed, parse(examples().getJSONObject(0).put("roster_stamp", stamp).toString()))
        }
        val unsupported = PhoneControlReply.Failure(PhoneControlOutcome.UNSUPPORTED)
        assertEquals(unsupported, parse(examples().getJSONObject(0).put("editor_state", "gone").toString()))
        val old = examples().getJSONObject(1).put("v", 1)
        old.remove("editor_state")
        old.remove("roster_stamp")
        assertEquals(unsupported, parse(old.toString()))
    }

    @Test
    fun acceptsBoundedDiscoveryAndRejectsAmbiguousRows() {
        val controller = "11".repeat(16)
        val controllers = examples().getJSONObject(1).toString()
        assertFalse(parse(controllers) is PhoneControlReply.Failure)
        val malformed = PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED)
        assertEquals(malformed, parse(controllers.replace("[\"$controller\"]", "[\"$controller\",\"$controller\"]")))
    }

    private fun sessionPage() = requireNotNull(javaClass.getResourceAsStream("/session-list-v3.json"))
        .bufferedReader().use { it.readText() }
        .let { JSONObject(it).put("v", 4).put("operate_sessions", true).toString() }

    @Test
    fun preservesTheSharedColourInputsAndExcludesDisposedSessions() {
        val fixture = generateSequence(File(requireNotNull(System.getProperty("user.dir"))).absoluteFile) { it.parentFile }
            .map { File(it, "tests/fixtures/session_status.json") }.first { it.isFile }
        val cases = JSONArray(fixture.readText())
        val page = JSONObject(sessionPage())
        val row = page.getJSONArray("sessions").getJSONObject(0)
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            for (key in listOf("status", "unread_turn_id", "failure")) row.put(key, case.opt(key))
            val reply = parse(page.toString())
            if (case.getString("colour") == "absent") {
                assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.UNSUPPORTED), reply)
            } else {
                val summary = (reply as PhoneControlReply.SessionList).sessions.single()
                assertEquals(case.getString("status"), summary.status)
                assertEquals(case.opt("unread_turn_id"), summary.unreadTurnId)
                assertEquals(case.opt("failure"), summary.failure)
            }
        }
    }

    @Test
    fun requiresIntactSessionListV4BeforePublishingRows() {
        val text = sessionPage()
        val page = JSONObject(text)
        val row = page.getJSONArray("sessions").getJSONObject(0)
        val subject = row.getString("subject_id")
        val reply = parse(text) as PhoneControlReply.SessionList
        assertEquals(1L, reply.listRevision)
        assertEquals(PhoneControlSessionSummary(subject, "same 🌿", "codex", "/work", "ready", false,
            false, "codex/prior-acp", "aa".repeat(16), "usage_limit", "session-5"), reply.sessions.single())
        val malformed = PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED)
        val unsupported = PhoneControlReply.Failure(PhoneControlOutcome.UNSUPPORTED)
        assertEquals(unsupported, parse(JSONObject(text).put("v", 3).apply { remove("operate_sessions") }.toString()))
        assertEquals(malformed, parse(JSONObject(text).apply { remove("operate_sessions") }.toString()))
        assertFalse(reply.unchecked)
        assertEquals(0, reply.hiddenCount)
        assertEquals(reply.copy(hiddenCount = 65535), parse(JSONObject(text).put("hidden_count", 65535).toString()))
        val missing = JSONObject(text).apply { remove("hidden_count") }
        assertEquals(malformed, parse(missing.toString()))
        assertEquals(unsupported, parse(missing.put("v", 2).toString()))
        for (invalid in listOf(-1, 65536, 1.5, "1", true, JSONObject.NULL)) {
            assertEquals(malformed, parse(JSONObject(text).put("hidden_count", invalid).toString()))
        }
        val partial = JSONObject(text).put("unchecked", true)
        assertEquals(reply.copy(unchecked = true), parse(partial.toString()))
        partial.remove("unchecked")
        assertEquals(malformed, parse(partial.toString()))
        assertEquals(malformed, parse(partial.put("unchecked", 1).toString()))
        assertEquals(unsupported, parse(JSONObject(text).put("v", 1).toString()))
        assertEquals(unsupported, parse(text.replace("usage_limit", "limit")))
        assertEquals(unsupported, parse(text.replace("ready", "disposed")))
        assertEquals(malformed, parse(text.padEnd(262_145)))
        assertEquals(malformed, parse(text.replace("\"failure\":", "\"failure\":\"warning\",\"failure\":")))
        assertEquals(malformed, parse(JSONObject(text).put("list_revision", 0).toString()))
        assertEquals(malformed, parse(JSONObject(text).put("next_after", "44".repeat(16)).toString()))
        assertEquals(malformed, parse(JSONObject(text).put("sessions", JSONArray().put(row).put(row)).toString()))
        for ((key, value) in listOf(
            "status" to "disposing", "name" to "é".repeat(257), "name_truncated" to true, "preview" to "text",
            "local_id" to "session-0", "local_id" to "private name", "local_id" to JSONObject.NULL,
            "session_id" to "other/id", "session_id" to "codex/", "session_id" to "codex/" + "x".repeat(8187),
            "unread_turn_id" to "00".repeat(16), "unread_turn_id" to "AA".repeat(16),
            "failure" to JSONObject.NULL, "session_id" to JSONObject.NULL, "unread_turn_id" to JSONObject.NULL,
        )) {
            val bad = JSONObject(text)
            bad.getJSONArray("sessions").getJSONObject(0).put(key, value)
            assertEquals(key, malformed, parse(bad.toString()))
        }
        for (key in listOf("failure", "local_id", "session_id", "unread_turn_id")) row.remove(key)
        row.put("status", "disposing")
        page.put("next_after", subject)
        assertEquals(subject, (parse(page.toString()) as PhoneControlReply.SessionList).nextAfter)
        row.remove("name_truncated")
        assertEquals(malformed, parse(page.toString()))
    }

    @Test
    fun usageLimitDiscoveryRowPreservesItsResetTimestamp() {
        val page = JSONObject(sessionPage())
        val row = page.getJSONArray("sessions").getJSONObject(0)
            .put("failure", "usage_limit").put("failure_resets_at", 4102444800L)
        val summary = (parse(page.toString()) as PhoneControlReply.SessionList).sessions.single()
        assertEquals(4102444800L, summary.failureResetsAt)
        assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED),
            parse(page.put("sessions", JSONArray().put(row.put("failure_resets_at", 0))).toString()))
    }
}

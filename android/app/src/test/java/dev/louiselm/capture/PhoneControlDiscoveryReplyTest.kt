package dev.louiselm.capture

import org.json.JSONArray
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
        val operation = "22".repeat(16)
        val subject = "33".repeat(16)
        val controllers = examples().getJSONObject(1).toString()
        val sessions = """{"v":1,"type":"session_list","controller_id":"$controller","operation_id":"$operation","sessions":[{"subject_id":"$subject","name":"same","agent":"mock","project":"/work","status":"ready","truncated":false}],"next_after":""}"""
        assertFalse(parse(controllers) is PhoneControlReply.Failure)
        assertFalse(parse(sessions) is PhoneControlReply.Failure)
        val malformed = PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED)
        assertEquals(malformed, parse(controllers.replace("[\"$controller\"]", "[\"$controller\",\"$controller\"]")))
        assertEquals(malformed, parse(sessions.replace("\"truncated\":false", "\"truncated\":false,\"extra\":1")))
        assertEquals(malformed, parse(sessions.replace("\"name\":\"same\"", "\"name\":\"${"x".repeat(513)}\"")))
    }
}

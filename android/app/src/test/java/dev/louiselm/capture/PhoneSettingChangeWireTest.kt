package dev.louiselm.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class PhoneSettingChangeWireTest {
    @Test
    fun acceptsOnlyBoundedOrderedAdvertisedChoices() {
        val page = """{"v":1,"type":"session_settings","controller_id":"${"01".repeat(16)}","subject_id":"${"02".repeat(16)}","operation_id":"${"03".repeat(16)}","revision":7,"options":[{"category":"model","name":"Model","choices":["A","B"],"selected":1}]}"""
        fun parse(text: String) = parsePhoneControlReply(text.toByteArray(Charsets.UTF_8))
        val parsed = parse(page)
        assertTrue(parsed is PhoneControlReply.SessionSettings)
        assertEquals(listOf(PhoneSettingChoice("model", "Model", listOf("A", "B"), 1)),
            (parsed as PhoneControlReply.SessionSettings).options)
        val turn = """{"id":"${"ab".repeat(16)}","settings":{"model":"A","effort":"High","mode":"Full access"}}"""
        assertTrue(parse(page.dropLast(1) + ",\"turn\":$turn}") is PhoneControlReply.SessionSettings)
        for (invalid in listOf(
            page.replace("\"selected\":1", "\"selected\":3"),
            page.replace("\"A\",\"B\"", "\"A\",\"A\""),
            page.replace("\"model\"", "\"other\""),
            page.replace("\"Model\"", "\"${"x".repeat(257)}\""),
            page.dropLast(1) + ",\"turn\":${turn.replace("ab".repeat(16), "00".repeat(16))}}",
            page.dropLast(1) + ",\"turn\":null}",
            page.dropLast(1) + ",\"turn\":${turn.dropLast(1)},\"extra\":true}}",
        )) assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED), parse(invalid))
    }

    @Test
    fun settingWritesRequireAnExplicitBoundedChoice() {
        fun request(payload: ByteArray, interaction: Boolean) = PhoneControlRequest(
            "01".repeat(16), 1, "02".repeat(16), "03".repeat(32), "04".repeat(16), "05".repeat(16),
            payload, "06".repeat(16), 7, interaction, action = 13,
        )
        request(byteArrayOf(1, 1, 2), true)
        for (invalid in listOf(byteArrayOf(1, 0, 1), byteArrayOf(1, 1, 51), byteArrayOf(1, 1, 1, 0))) {
            try {
                request(invalid, true)
                throw AssertionError("invalid choice accepted")
            } catch (_: IllegalArgumentException) {
                // Expected wire validation refusal.
            }
        }
        try {
            request(byteArrayOf(1, 1, 2), false)
            throw AssertionError("background write accepted")
        } catch (_: IllegalArgumentException) {
            // A setting change is always explicit.
        }
    }
}

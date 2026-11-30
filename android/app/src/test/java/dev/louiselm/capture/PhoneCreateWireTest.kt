package dev.louiselm.capture

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class PhoneCreateWireTest {
    @Test
    fun creationBindsAnOpaqueProjectAndANewSessionSubject() {
        val project = "11".repeat(16)
        val payload = phoneControlCreatePayload(project, "codex")
        assertArrayEquals(byteArrayOf(1) + phoneControlHex(project, 16) + "codex".toByteArray(), payload)
        fun request(subject: String, value: ByteArray) = PhoneControlRequest(
            "22".repeat(16), 1, "33".repeat(16), "44".repeat(32), "55".repeat(16), subject,
            value, "66".repeat(16), 0, true, action = 51,
        )
        request("77".repeat(16), payload)
        assertThrows(IllegalArgumentException::class.java) { request("00".repeat(16), payload) }
        assertThrows(IllegalArgumentException::class.java) { phoneControlCreatePayload("00".repeat(16), "codex") }
        assertThrows(IllegalArgumentException::class.java) { phoneControlCreatePayload("/arbitrary/path", "codex") }
        assertThrows(IllegalArgumentException::class.java) { phoneControlCreatePayload(project, "") }
        assertThrows(IllegalArgumentException::class.java) { phoneControlCreatePayload(project, "bad\u0000agent") }
    }
}

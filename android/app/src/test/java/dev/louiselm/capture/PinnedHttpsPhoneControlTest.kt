package dev.louiselm.capture

import java.io.IOException
import java.io.OutputStream
import java.net.URL
import java.security.cert.Certificate
import javax.net.ssl.HttpsURLConnection
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements

// Replace only connection creation; the real pinned POST controls when the
// signed body can first leave the phone. No test opens a network connection.
@Implements(PinnedHttps::class, isInAndroidSdk = false)
class PhoneControlConnectionFixture {
    companion object {
        var failBeforeWrite = false
        var stall = false
        var observedTimeout = 0
        var opened = 0
        var writes = 0

        @JvmStatic
        @Implementation(methodName = "connection")
        fun connection(@Suppress("UNUSED_PARAMETER") url: String, @Suppress("UNUSED_PARAMETER") pin: String): HttpsURLConnection {
            opened++
            return object : HttpsURLConnection(URL("https://example.invalid")) {
                init { readTimeout = 180_000 }
                override fun getResponseCode(): Int {
                    observedTimeout = readTimeout
                    throw java.net.SocketTimeoutException()
                }
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getCipherSuite() = error("unused")
                override fun getLocalCertificates(): Array<Certificate>? = null
                override fun getServerCertificates(): Array<Certificate> = error("unused")
                override fun getOutputStream(): OutputStream {
                    if (stall) return java.io.ByteArrayOutputStream()
                    if (failBeforeWrite) throw IOException("fixture could not open output")
                    return object : OutputStream() {
                        override fun write(value: Int) {
                            writes++
                            throw IOException("fixture write might have reached receiver")
                        }
                    }
                }
            }
        }
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [PhoneControlConnectionFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
class PinnedHttpsPhoneControlTest {
    @Test
    fun stalledSessionReadReleasesSharedWorkerWithinTwoPollIntervals() {
        val config = PairingConfig("invalid", "aa".repeat(32), "fixture", "dummy")
        PhoneControlConnectionFixture.stall = true
        try {
            val reply = PinnedHttps.phoneControl(config, "request", JSONObject().put("v", 1).put("type", "request")
                .put("request", JSONObject().put("action", 1))) { true }
            assertTrue(reply is PhoneControlReply.Failure && reply.transportFailure)
            assertTrue("read timeout ${PhoneControlConnectionFixture.observedTimeout}",
                PhoneControlConnectionFixture.observedTimeout in 1..10_000)
        } finally {
            PhoneControlConnectionFixture.stall = false
        }
    }

    @Test
    fun openingOutputFailureIsDifferentFromAnAttemptedBodyWrite() {
        // Invalid URL ensures no real socket can open even if shadow wiring fails.
        val config = PairingConfig("invalid", "aa".repeat(32), "fixture", "dummy")
        val body = JSONObject().put("v", 1).put("type", "request")
        PhoneControlConnectionFixture.opened = 0
        PhoneControlConnectionFixture.writes = 0
        PhoneControlConnectionFixture.failBeforeWrite = true
        val unsent = PinnedHttps.phoneControl(config, "request", body) { true }
        assertEquals(1, PhoneControlConnectionFixture.opened)
        assertEquals(0, PhoneControlConnectionFixture.writes)
        assertTrue(unsent is PhoneControlReply.Failure)
        assertEquals(PhoneControlOutcome.UNAVAILABLE, (unsent as PhoneControlReply.Failure).outcome)
        assertTrue(unsent.notTransmitted)

        PhoneControlConnectionFixture.failBeforeWrite = false
        val attempted = PinnedHttps.phoneControl(config, "request", body) { true }
        assertEquals(2, PhoneControlConnectionFixture.opened)
        assertEquals(1, PhoneControlConnectionFixture.writes)
        assertTrue(attempted is PhoneControlReply.Failure)
        assertEquals(PhoneControlOutcome.UNAVAILABLE, (attempted as PhoneControlReply.Failure).outcome)
        assertFalse(attempted.notTransmitted)
    }
}

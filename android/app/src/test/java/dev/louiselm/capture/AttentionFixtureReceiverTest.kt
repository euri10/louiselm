package dev.louiselm.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.FixMethodOrder
import org.junit.Test
import org.junit.runner.RunWith
import org.junit.runners.MethodSorters
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadow.api.Shadow
import java.util.concurrent.Executors

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], instrumentedPackages = ["dev.louiselm.capture"])
@FixMethodOrder(MethodSorters.NAME_ASCENDING)
class AttentionFixtureReceiverTest {
    // Deliberately initialize the long-lived Kotlin object before installing
    // its shadow in the same Robolectric sandbox, like the phone Activity tests.
    @Test
    fun firstInitializeTransport() {
        assertNotNull(Shadow.extract<Any>(PinnedHttps))
    }

    @Test
    @Config(shadows = [AttentionFixtureReceiver::class])
    fun thenFetchAttention() {
        val executor = Executors.newSingleThreadExecutor()
        try {
            // Invalid URL: even if shadow dispatch breaks, no network is used.
            val config = PairingConfig("invalid", "aa".repeat(32), "fixture", "dummy")
            val result = executor.submit<AttentionFetch> { PinnedHttps.fetchAttention(config) }.get()
            assertEquals(parseAttentionResponse(invalidatedAttentionPayload), result)
        } finally {
            executor.shutdownNow()
        }
    }
}

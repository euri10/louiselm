package dev.louiselm.capture

import android.content.Context
import android.os.Looper
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements

// Synthetic identifiers; this is a structural fixture, not a physical-device capture.
internal val sessionAttentionPayload = """
    {"generation":7,"items":[{
      "subject_kind":"session","subject_id":"fixture-session",
      "kind":"session_failed",
      "source_operation_id":"11111111-2222-4333-8444-555555555555",
      "created_at_ms":123,"eligible":true,
      "reason":"Session failed"
    }]}
""".trimIndent()

// Replace only credential storage and transport; Activity scheduling, parsing,
// cache and presentation remain real. No receiver or Keystore is accessed.
@Implements(PairingStore::class, isInAndroidSdk = false)
class AttentionFixturePairing {
    @Implementation
    fun binding(): String? = RuntimeEnvironment.getApplication()
        .getSharedPreferences("attention-fixture", Context.MODE_PRIVATE).getString("binding", "fixture-pair")

    @Implementation(methodName = "load")
    internal fun load(): PairingConfig = PairingConfig("https://192.0.2.1", "aa".repeat(32), "fixture", "dummy")
}

@Implements(PinnedHttps::class, isInAndroidSdk = false)
class AttentionFixtureReceiver {
    companion object {
        // A reused sandbox may already have initialized PinnedHttps.INSTANCE
        // without this shadow. Stateless static dispatch avoids casting the
        // old attached shadow data to AttentionFixtureReceiver.
        @JvmStatic
        @Implementation(methodName = "fetchAttention")
        internal fun fetchAttention(@Suppress("UNUSED_PARAMETER") config: PairingConfig): AttentionFetch {
            check(Looper.myLooper() != Looper.getMainLooper())
            val options = RuntimeEnvironment.getApplication().getSharedPreferences("attention-fixture", Context.MODE_PRIVATE)
            options.edit().putInt("fetches", options.getInt("fetches", 0) + 1).commit()
            if (options.getBoolean("offline", false)) return AttentionFetch.Retry("receiver is offline")
            return parseAttentionResponse(checkNotNull(options.getString("payload", sessionAttentionPayload)))
        }
    }
}

package dev.louiselm.capture

import android.content.Context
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

// Supply a paired device without accessing the Keystore.
@Implements(PairingStore::class, isInAndroidSdk = false)
class AttentionFixturePairing {
    @Implementation
    fun binding(): String? = RuntimeEnvironment.getApplication()
        .getSharedPreferences("attention-fixture", Context.MODE_PRIVATE).getString("binding", "fixture-pair")

    @Implementation(methodName = "load")
    internal fun load(): PairingConfig = PairingConfig("https://192.0.2.1", "aa".repeat(32), "fixture", "dummy")
}

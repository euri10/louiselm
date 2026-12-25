package dev.louiselm.capture

import org.json.JSONObject
import org.json.JSONException
import java.net.URI

// capture-service/src/store.rs MAX_CAPTURE_BYTES
internal const val MAX_CAPTURE_BYTES = 20L * 1024 * 1024

internal enum class UploadDisposition {
    SUCCESS,
    TOO_LARGE,
    RETRY,
    OPERATOR_ACTION,
}

internal enum class PairingTransition {
    FIRST_PAIR,
    ENDPOINT_UPDATE,
    CREDENTIAL_RENEWAL,
    RECEIVER_MIGRATION,
}

internal enum class AttentionKind(val reason: String) {
    TURN_READY("Agent turn is ready"),
    PERMISSION_REQUIRED("Permission is required"),
    SESSION_FAILED("Session failed"),
    ;

    companion object {
        fun parse(value: String): AttentionKind = when (value) {
            "turn_ready" -> TURN_READY
            "permission_required" -> PERMISSION_REQUIRED
            "session_failed" -> SESSION_FAILED
            else -> throw IllegalArgumentException("attention kind is unsupported")
        }
    }
}

internal data class AttentionItem(
    val subjectId: String,
    val kind: AttentionKind,
    val sourceOperationId: String,
    val createdAtMs: Long,
    val eligible: Boolean,
    val sessionName: String? = null,
    val phoneControl: PhoneControlTarget? = null,
    val stopped: Boolean = false,
)

internal data class AttentionSnapshot(
    val generation: Long,
    val items: List<AttentionItem>,
) {
    companion object {
        fun parse(payload: String): AttentionSnapshot {
            require(payload.toByteArray(Charsets.UTF_8).size <= MAX_ATTENTION_RESPONSE) { "attention response is too large" }
            val value = JSONObject(payload)
            requireKeys(value, setOf("generation", "items"), "attention snapshot")
            val generation = requireLong(value, "generation")
            require(generation >= 0) { "attention generation is invalid" }
            val array = value.getJSONArray("items")
            val items = ArrayList<AttentionItem>(array.length())
            for (index in 0 until array.length()) {
                items += parseItem(array.getJSONObject(index))
            }
            return AttentionSnapshot(generation, items)
        }

        private fun parseItem(value: JSONObject): AttentionItem {
            requireKeys(
                value,
                setOf(
                    "subject_kind",
                    "subject_id",
                    "session_name",
                    "kind",
                    "source_operation_id",
                    "created_at_ms",
                    "eligible",
                    "reason",
                    "phone_control",
                    "stopped",
                ),
                "attention item",
            )
            require(requireString(value, "subject_kind") == "session") { "attention subject kind is unsupported" }
            val subjectId = requireString(value, "subject_id")
            val phoneControl = if (value.has("phone_control") && !value.isNull("phone_control")) {
                val target = value.getJSONObject("phone_control")
                requireKeys(target, setOf("controller_id", "subject_id"), "phone target")
                PhoneControlTarget(requireString(target, "controller_id"), requireString(target, "subject_id"))
            } else null
            val sessionName = optionalString(value, "session_name")
            if (sessionName != null) {
                require(sessionName.isNotBlank() &&
                    sessionName.toByteArray(Charsets.UTF_8).size <= 256 &&
                    sessionName.none { it.isISOControl() || it == '\u2028' || it == '\u2029' }) {
                    "attention session_name is invalid"
                }
            }
            require(validAttentionId(subjectId)) { "attention subject id is invalid" }
            val kind = AttentionKind.parse(requireString(value, "kind"))
            val stopped = if (value.has("stopped")) {
                val raw = value.get("stopped")
                require(raw is Boolean) { "attention stopped status is invalid" }
                raw
            } else false
            require(!stopped || kind == AttentionKind.TURN_READY) {
                "attention stopped status requires a Session turn"
            }
            val sourceOperationId = requireString(value, "source_operation_id")
            require(validCanonicalUuid(sourceOperationId)) { "attention operation id is invalid" }
            val createdAtMs = requireLong(value, "created_at_ms")
            require(createdAtMs > 0) { "attention creation time is invalid" }
            val reason = requireString(value, "reason")
            require(reason == kind.reason) { "attention reason is invalid" }
            val eligible = value.get("eligible")
            require(eligible is Boolean) { "attention eligibility is invalid" }
            return AttentionItem(
                subjectId,
                kind,
                sourceOperationId,
                createdAtMs,
                eligible,
                sessionName,
                phoneControl,
                stopped,
            )
        }

        private fun requireString(value: JSONObject, key: String): String {
            val field = value.get(key)
            require(field is String) { "attention $key must be a string" }
            return field
        }

        private fun requireLong(value: JSONObject, key: String): Long = when (val field = value.get(key)) {
            is Int -> field.toLong()
            is Long -> field
            else -> throw IllegalArgumentException("attention $key must be an integer in range")
        }

        private fun optionalString(value: JSONObject, key: String): String? {
            if (!value.has(key) || value.isNull(key)) return null
            return requireString(value, key)
        }

        private fun requireKeys(value: JSONObject, allowed: Set<String>, label: String) {
            val keys = value.keys()
            while (keys.hasNext()) require(keys.next() in allowed) { "$label contains an unsupported field" }
        }

        private const val MAX_ATTENTION_RESPONSE = 64 * 1024
    }
}

internal sealed class AttentionFetch {
    data class Success(val snapshot: AttentionSnapshot) : AttentionFetch()
    data class Retry(val message: String) : AttentionFetch()
    data class OperatorAction(val message: String) : AttentionFetch()
}

/** Convert untrusted private-inbox JSON into a sanitized fetch result, without effects. */
internal fun parseAttentionResponse(payload: String): AttentionFetch = try {
    AttentionFetch.Success(AttentionSnapshot.parse(payload))
} catch (_: JSONException) {
    AttentionFetch.OperatorAction("receiver returned an invalid Attention inbox")
} catch (_: IllegalArgumentException) {
    AttentionFetch.OperatorAction("receiver returned an invalid Attention inbox")
}

internal fun validCanonicalUuid(value: String): Boolean {
    if (value.length != 36 || value.lowercase() != value) return false
    if (listOf(8, 13, 18, 23).any { value[it] != '-' }) return false
    val compact = value.replace("-", "")
    return compact.length == 32 && compact.all { it in '0'..'9' || it in 'a'..'f' }
}

private fun validAttentionId(value: String): Boolean =
    value.isNotEmpty() &&
        value.toByteArray(Charsets.UTF_8).size <= 256 &&
        value.none { it.isWhitespace() || it.isISOControl() }

internal fun pairingTransition(currentIdentity: String?, offeredIdentity: String): PairingTransition = when {
    currentIdentity == null -> PairingTransition.FIRST_PAIR
    currentIdentity == offeredIdentity -> PairingTransition.ENDPOINT_UPDATE
    else -> PairingTransition.RECEIVER_MIGRATION
}

internal fun queueBelongsToReceiver(ownerIdentity: String?, receiverIdentity: String): Boolean =
    ownerIdentity != null && ownerIdentity == receiverIdentity

internal fun uploadDisposition(status: Int): UploadDisposition = when {
    status == 200 || status == 201 -> UploadDisposition.SUCCESS
    status == 413 -> UploadDisposition.TOO_LARGE
    status == 408 || status == 429 || status >= 500 -> UploadDisposition.RETRY
    else -> UploadDisposition.OPERATOR_ACTION
}

internal fun decodeSha256(value: String): ByteArray? {
    if (value.length != 64 || value.any { it.digitToIntOrNull(16) == null }) return null
    return ByteArray(32) { index -> value.substring(index * 2, index * 2 + 2).toInt(16).toByte() }
}

internal fun validReceiverUrl(value: String): Boolean = runCatching {
    val uri = URI(value)
    uri.scheme == "https" &&
        !uri.host.isNullOrBlank() &&
        uri.userInfo == null &&
        uri.fragment == null &&
        (uri.path.isNullOrEmpty() || uri.path == "/")
}.getOrDefault(false)

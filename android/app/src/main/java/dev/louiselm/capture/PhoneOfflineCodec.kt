package dev.louiselm.capture

import org.json.JSONArray
import org.json.JSONObject

/** Drop live controls and requests from saved pages and private draft context. */
internal fun PhoneControlReply.SessionPage.offlineCopy() = copy(
    projectPath = null, context = null, limits = null, settings = PhoneSessionSettings(), currentPermission = null, currentInteractions = null,
    queue = null, stopTurnId = null, operateSessions = false, unreadTurnId = null, answerSeq = null, failure = null,
)

/** Encode a closed owner page without live settings, revalidating the network bounds. */
internal fun encodePhoneOfflinePage(page: PhoneControlReply.SessionPage): ByteArray {
    fun encode(entry: PhoneControlEntry): JSONObject {
        val item = JSONObject().put("seq", entry.seq).put("truncated", entry.truncated)
        when (entry) {
            is PhoneControlEntry.Thinking -> item.put("kind", "thinking").put("text", entry.text)
            is PhoneControlEntry.Message -> item.put("kind", "message").put("role", entry.role).put("text", entry.text)
            is PhoneControlEntry.Tool -> item.put("kind", "tool").put("id", entry.id).put("title", entry.title)
                .put("status", entry.status).put("content", entry.content)
                .put("outcome", entry.denialReason?.let { "denied" }).put("reason", entry.denialReason)
            is PhoneControlEntry.Question -> {
                val options = JSONArray()
                for (option in entry.options) options.put(JSONObject().put("label", option.label)
                    .put("description", option.description).put("preview", option.preview))
                item.put("kind", "question").put("request_id", entry.requestId).put("question", entry.question)
                    .put("options", options).put("mode", entry.mode).put("multi_select", entry.multiSelect)
            }
            is PhoneControlEntry.Plan -> item.put("kind", "plan").put("request_id", entry.requestId).put("text", entry.text)
        }
        return item
    }
    val entries = JSONArray()
    for (entry in page.entries) entries.put(encode(entry))
    val source = page.source
    val extended = page.exchangeUser != null || page.entries.any { it is PhoneControlEntry.Thinking }
    val json = JSONObject().put("v", if (extended) 1 else 2)
        .put("type", if (extended) "saved_session_page" else "session_page")
        .put("exchange_user", page.exchangeUser?.let(::encode))
        .put("controller_id", page.controllerId).put("subject_id", page.subjectId).put("operation_id", page.operationId)
        .put("revision", page.revision).put("status", page.status).put("entries", entries)
        .put("next_before", page.nextBefore).put("complete", page.complete)
        .put("source", JSONObject().put("replay", source.replay).put("archive", source.archive)
            .put("redaction", source.redaction).put("missing", source.missing).put("truncated", source.truncated))
    val encoded = json.toString().toByteArray(Charsets.UTF_8)
    require(parsePhoneOfflinePage(encoded) == page.offlineCopy()) { "invalid offline Session page" }
    return encoded
}

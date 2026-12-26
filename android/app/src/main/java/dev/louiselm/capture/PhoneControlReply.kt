package dev.louiselm.capture

import android.util.JsonReader
import android.util.JsonToken
import java.io.IOException
import java.io.StringReader
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.security.MessageDigest

internal enum class PhoneControlOutcome {
    UNAUTHENTICATED, EXPIRED, REVOKED, OUT_OF_SCOPE, STALE_SUBJECT, UNAVAILABLE, MALFORMED, UNSUPPORTED,
}

internal enum class PhoneEditorState { RUNNING, STOPPED, UNKNOWN }

internal enum class EnrollmentEnd { REFUSED, CANCELLED, EXPIRED }

internal sealed class PhoneControlReply {
    data class EndedOffer(val enrollmentId: String, val reason: EnrollmentEnd) : PhoneControlReply()
    /** [notTransmitted] is local transport proof, never decoded from a receiver reply. */
    data class Failure(val outcome: PhoneControlOutcome, val notTransmitted: Boolean = false,
        val transportFailure: Boolean = false) : PhoneControlReply()
    data class Offer(val enrollmentId: String, val matchingCode: String, val receiverIdentity: String, val expiresAtMs: Long) : PhoneControlReply() {
        override fun toString() = "Offer(redacted)"
    }
    data class Pending(val enrollmentId: String, val matchingCode: String, val keyHash: String, val readKeyHash: String) : PhoneControlReply() {
        override fun toString() = "Pending(redacted)"
    }
    data class Granted(val enrollmentId: String, val grantId: String, val revision: Long, val keyHash: String,
        val receiverIdentity: String, val readKeyHash: String) : PhoneControlReply()
    data class Challenge(val grantId: String, val revision: Long, val receiverIdentity: String, val challengeId: String, val challenge: String, val expiresAtMs: Long) : PhoneControlReply()
    data class Unlocked(val grantId: String, val revision: Long, val periodId: String, val idleExpiresAtMs: Long,
        val absoluteExpiresAtMs: Long, val sendSupported: Boolean? = null) : PhoneControlReply()
    data class SessionPage(
        val controllerId: String, val subjectId: String, val operationId: String,
        val revision: Long, val status: String, val entries: List<PhoneControlEntry>,
        val nextBefore: Long, val complete: Boolean, val source: PhoneHistorySource,
        val settings: PhoneSessionSettings = PhoneSessionSettings(),
        val currentPermission: PhoneCurrentPermission? = null,
        val currentInteractions: PhoneCurrentInteractions? = null,
        val queue: PhoneSessionQueue? = null,
        val stopTurnId: String? = null,
        val operateSessions: Boolean = false,
        val unreadTurnId: String? = null,
        val answerSeq: Long? = null,
        val failure: String? = null,
        val failureResetsAt: Long? = null,
        val exchangeUser: PhoneControlEntry.Message? = null,
        val context: PhoneContextUsage? = null,
        val limits: PhoneAccountLimits? = null,
        val projectPath: String? = null,
    ) : PhoneControlReply()
    data class AnswerSeen(val controllerId: String, val subjectId: String, val operationId: String,
        val turnId: String, val revision: Long) : PhoneControlReply()
    data class SessionSettings(val controllerId: String, val subjectId: String, val operationId: String,
        val revision: Long, val options: List<PhoneSettingChoice>, val turn: PhoneTurnSettings? = null) : PhoneControlReply()
    data class Ended(val periodId: String) : PhoneControlReply()
    data class ControllerList(val operationId: String, val controllers: List<String>, val nextAfter: String,
        val editorState: PhoneEditorState, val rosterStamp: String) : PhoneControlReply()
    data class SessionList(val controllerId: String, val operationId: String,
        val sessions: List<PhoneControlSessionSummary>, val nextAfter: String, val listRevision: Long, val unchecked: Boolean,
        val hiddenCount: Int, val operateSessions: Boolean = false) : PhoneControlReply()
    data class SelectionList(val controllerId: String, val operationId: String,
        val agents: List<String>, val projects: List<PhoneSelectionProject>, val nextAfter: String,
        val operateSessions: Boolean) : PhoneControlReply()
    data class AttentionDismissed(val requestId: String, val generation: Long, val dismissed: Long) : PhoneControlReply()
    data class NotificationTarget(val requestId: String, val target: PhoneControlTarget) : PhoneControlReply()
    data class NotificationCheck(val requestId: String, val cleared: Map<WakeReference, PhoneControlTarget>) : PhoneControlReply()
    data class AttentionRecorded(val requestId: String, val generation: Long, val items: List<PhoneRecordedAttention>) : PhoneControlReply()
    data class AttentionSeen(val requestId: String, val generation: Long, val cleared: Long) : PhoneControlReply()
    data class ActionExcluded(val requestId: String, val operationId: String, val receiverIdentity: String,
        val atMs: Long, val evidence: String) : PhoneControlReply()
    data class ActionHistory(val requestId: String, val record: PhoneActionRecord) : PhoneControlReply()
    data class ActionHistoryPage(val requestId: String, val records: List<PhoneActionRecord>, val nextAfter: String) : PhoneControlReply()
    data class VoiceHistory(val requestId: String, val records: List<PhoneVoiceRow>, val nextAfter: String) : PhoneControlReply()
    data class VoiceResult(val requestId: String, val id: String, val receiver: String, val target: PhoneControlTarget,
        val project: String, val agent: String, val draft: String, val revision: String,
        val offset: Int, val nextOffset: Int, val totalBytes: Int, val text: String) : PhoneControlReply()
}

internal data class PhoneRecordedAttention(
    val subjectId: String, val sourceOperationId: String, val connectionId: String, val agent: String,
    val evidenceDigest: String, val text: String,
)

internal data class PhoneVoiceRow(val id: String, val target: PhoneControlTarget, val project: String,
    val agent: String, val hasResult: Boolean, val state: String, val failure: String)

internal data class PhoneVoiceTranscript(val row: PhoneVoiceRow, val receiver: String,
    val draft: String, val revision: String, val totalBytes: Int, val text: String?, val firstPage: PhoneVoicePage)

internal data class PhoneVoicePage(val offset: Int, val nextOffset: Int, val text: String)

internal data class PhoneControlSessionSummary(
    val subjectId: String, val name: String, val agent: String, val project: String,
    val status: String, val truncated: Boolean, val nameTruncated: Boolean,
    val sessionId: String? = null, val unreadTurnId: String? = null, val failure: String? = null,
    val localId: String? = null,
    val failureResetsAt: Long? = null,
)

internal data class PhoneSelectionProject(val id: String, val path: String)

internal enum class PhoneActionState { UNKNOWN, INTERRUPTED, ACCEPTED, QUEUED, DISPATCHED, COMPLETED, REMOVED, REJECTED, FENCED_NO_EFFECT, DETAILS_REMOVED }

internal data class PhoneReplacementLink(val targetTurnId: String, val entryId: String?, val originalOperationId: String?)

internal data class PhoneActionRecord(
    val operationId: String, val receiverIdentity: String, val controllerId: String, val subjectId: String,
    val action: Int, val payloadHash: String, val grantId: String, val grantRevision: Long, val periodId: String,
    val expectedRevision: Long, val recordedAtMs: Long, val updatedAtMs: Long,
    val state: PhoneActionState, val evidence: String,
    val acceptedEvidence: String, val dispatchedEvidence: String, val completedEvidence: String,
    val replacement: PhoneReplacementLink? = null,
)

internal data class PhoneControlOption(val label: String, val description: String, val preview: String)

internal data class PhoneContextUsage(val used: Long, val size: Long, val percent: Long, val stale: Boolean)
internal data class PhoneAccountLimits(val status: String, val summary: String?)
internal data class PhoneCurrentPermission(
    val title: String, val options: List<String>, val incomplete: Boolean,
    val command: String? = null, val reason: String? = null,
)

internal data class PhoneCurrentInteractions(val entries: List<PhoneControlEntry>, val incomplete: Boolean)

internal data class PhoneHistorySource(
    val replay: String, val archive: String, val redaction: String, val missing: Boolean, val truncated: Boolean,
)

internal data class PhoneSessionSettings(val model: String = "", val effort: String = "", val mode: String = "")
internal data class PhoneTurnSettings(val id: String, val settings: PhoneSessionSettings)
internal data class PhoneSettingChoice(val category: String, val name: String, val choices: List<String>, val selected: Int)

internal data class PhoneQueueEntry(val id: String, val text: String, val truncated: Boolean)
internal data class PhoneQueueActive(val entry: PhoneQueueEntry, val status: String)
internal data class PhoneQueueReplacement(val entry: PhoneQueueEntry, val status: String, val cancellation: String,
    val targetTurnId: String? = null, val phoneOperationId: String? = null)
internal data class PhoneQueueStop(val targetTurnId: String, val status: String)
internal data class PhoneSessionQueue(val revision: Long, val paused: Boolean, val uncertain: Boolean,
    val entries: List<PhoneQueueEntry>, val active: PhoneQueueActive?, val replacement: PhoneQueueReplacement?,
    val stop: PhoneQueueStop? = null)

internal sealed class PhoneControlEntry(open val seq: Long, open val truncated: Boolean) {
    data class Message(override val seq: Long, val role: String, val text: String, override val truncated: Boolean) : PhoneControlEntry(seq, truncated)
    data class Thinking(override val seq: Long, val text: String, override val truncated: Boolean) : PhoneControlEntry(seq, truncated)
    data class Tool(override val seq: Long, val id: String, val title: String, val status: String, val content: String,
        override val truncated: Boolean, val denialReason: String? = null) : PhoneControlEntry(seq, truncated)
    data class Question(override val seq: Long, val requestId: String, val question: String, val options: List<PhoneControlOption>, val multiSelect: Boolean, override val truncated: Boolean, val mode: String) : PhoneControlEntry(seq, truncated)
    data class Plan(override val seq: Long, val requestId: String, val text: String, override val truncated: Boolean) : PhoneControlEntry(seq, truncated)
}

internal class UnsupportedReply : Exception()
internal data object PhoneWireNull

private fun readWireValue(reader: JsonReader, depth: Int): Any {
    require(depth <= 6) { "nested wire value" }
    return when (reader.peek()) {
        JsonToken.BEGIN_OBJECT -> {
            val fields = mutableMapOf<String, Any>()
            reader.beginObject()
            while (reader.hasNext()) {
                val name = reader.nextName()
                require(name !in fields && fields.size < 32) { "duplicate or excessive fields" }
                fields[name] = readWireValue(reader, depth + 1)
            }
            reader.endObject()
            fields
        }
        JsonToken.BEGIN_ARRAY -> {
            val values = mutableListOf<Any>()
            reader.beginArray()
            while (reader.hasNext()) {
                require(values.size < 50) { "excessive array" }
                values.add(readWireValue(reader, depth + 1))
            }
            reader.endArray()
            values
        }
        JsonToken.STRING -> reader.nextString().also { require(validWireString(it, 65_536)) }
        JsonToken.NUMBER -> reader.nextString().also {
            require(it.matches(Regex("0|[1-9][0-9]*"))) { "invalid integer" }
        }.toLong().also { require(it <= 9_007_199_254_740_991L) }
        JsonToken.BOOLEAN -> reader.nextBoolean()
        JsonToken.NULL -> { reader.nextNull(); PhoneWireNull }
        else -> throw IllegalArgumentException("invalid field")
    }
}

internal fun Any.wireObject(): Map<String, Any> {
    require(this is Map<*, *> && keys.all { it is String } && values.all { it != null })
    @Suppress("UNCHECKED_CAST") // readWireValue constructs only string-keyed maps with non-null values.
    return this as Map<String, Any>
}

internal fun Map<String, Any>.wireString(name: String, maxBytes: Int = 8192): String =
    (this[name] as? String ?: throw IllegalArgumentException("invalid $name")).also { require(validWireString(it, maxBytes)) }
internal fun Map<String, Any>.wireNumber(name: String): Long = this[name] as? Long ?: throw IllegalArgumentException("invalid $name")
internal fun Map<String, Any>.wireBoolean(name: String): Boolean = this[name] as? Boolean ?: throw IllegalArgumentException("invalid $name")
internal fun Map<String, Any>.wireArray(name: String): List<*> = this[name] as? List<*> ?: throw IllegalArgumentException("invalid $name")
internal fun Map<String, Any>.wireKeys(vararg names: String) = require(keys == names.toSet()) { "invalid fields" }
internal fun Map<String, Any>.wireHex(name: String, size: Int): String = wireString(name).also { phoneControlHex(it, size) }

private fun parseContext(value: Any): PhoneContextUsage {
    val context = value.wireObject()
    context.wireKeys("used", "size", "percent", "stale")
    val size = context.wireNumber("size").also { require(it > 0) }
    val percent = context.wireNumber("percent").also { require(it in 0..100) }
    return PhoneContextUsage(context.wireNumber("used"), size, percent, context.wireBoolean("stale"))
}

private fun parseLimits(value: Any): PhoneAccountLimits {
    val limits = value.wireObject()
    require(limits.keys - "summary" == setOf("status"))
    val summary = limits["summary"]?.let { limits.wireString("summary", 2048).also { require(it.isNotBlank()) } }
    val status = limits.wireString("status")
    when (status) {
        "fresh" -> require(summary != null)
        "stale", "loading" -> Unit
        "unlimited", "unsupported", "unavailable", "unknown" -> require(summary == null)
        else -> throw UnsupportedReply()
    }
    return PhoneAccountLimits(status, summary)
}

private fun parsePermission(value: Map<String, Any>): PhoneCurrentPermission {
    require(value.keys - setOf("command", "reason") == setOf("kind", "title", "options", "incomplete"))
    val title = value.wireString("title")
    val options = value.wireArray("options").map { label ->
        require(label is String && validWireString(label, 8192))
        label
    }
    require(options.sumOf { it.toByteArray(Charsets.UTF_8).size } <= 16_384)
    val incomplete = value.wireBoolean("incomplete")
    require(incomplete || title.isNotBlank() && options.isNotEmpty() && options.all { it.isNotBlank() })
    val reason = value["reason"]?.let { value.wireString("reason").also { require(it.isNotBlank()) } }
    val command = value["command"]?.let { value.wireString("command") }
    when (value.wireString("kind")) {
        "command" -> require(incomplete || command != null)
        "other" -> require(command == null)
        else -> throw UnsupportedReply()
    }
    if (command != null) {
        JsonReader(StringReader(command)).use { reader ->
            val argv = readWireValue(reader, 0)
            require(argv is List<*> && argv.isNotEmpty() && argv.all { it is String && it.isNotEmpty() })
            require((argv.first() as String).isNotBlank())
            require(reader.peek() == JsonToken.END_DOCUMENT)
        }
    }
    return PhoneCurrentPermission(title, options, incomplete, command, reason)
}

private fun parseSessionSettings(value: Any): PhoneSessionSettings {
    val values = value.wireObject()
    values.wireKeys("model", "effort", "mode")
    fun label(name: String) = values.wireString(name, 256).also {
        require(it.none { char -> char.code < 32 || char.code == 127 })
    }
    return PhoneSessionSettings(label("model"), label("effort"), label("mode"))
}

internal fun phoneCloseEvidence(phase: String, operation: String, subject: String, failure: String = ""): String {
    val text = "louiselm-phone-owner-$phase-v1:$operation:$subject$failure"
    return phoneControlHex(MessageDigest.getInstance("SHA-256").digest(text.toByteArray()))
}

private fun parseActionRecord(value: Any): PhoneActionRecord {
    val record = value.wireObject()
    val fields = arrayOf("operation_id", "receiver_identity", "controller_id", "subject_id", "action", "payload_hash",
        "grant_id", "grant_revision", "period_id", "expected_revision", "recorded_at_ms", "updated_at_ms", "state", "evidence",
        "accepted_evidence", "dispatched_evidence", "completed_evidence")
    if (record.containsKey("replacement")) record.wireKeys(*(fields + "replacement")) else record.wireKeys(*fields)
    val state = PhoneActionState.entries.firstOrNull { it.name.lowercase() == record.wireString("state") }
        ?: throw UnsupportedReply()
    val evidence = record.wireString("evidence")
    if (state == PhoneActionState.UNKNOWN || state == PhoneActionState.DETAILS_REMOVED) require(evidence.isEmpty()) else phoneControlHex(evidence, 32)
    val accepted = record.wireString("accepted_evidence")
    val dispatched = record.wireString("dispatched_evidence")
    val completed = record.wireString("completed_evidence")
    listOf(accepted, dispatched, completed).filter { it.isNotEmpty() }.forEach { phoneControlHex(it, 32) }
    val action = record.wireNumber("action")
    when (state) {
        PhoneActionState.UNKNOWN -> require(completed.isEmpty())
        PhoneActionState.INTERRUPTED -> require(dispatched.isNotEmpty() && completed.isEmpty() &&
            (action == 3L && accepted.isNotEmpty() || action == 11L && accepted.isEmpty()))
        PhoneActionState.ACCEPTED, PhoneActionState.QUEUED -> require(evidence == accepted && dispatched.isEmpty() && completed.isEmpty())
        PhoneActionState.DISPATCHED -> require(evidence == dispatched && completed.isEmpty())
        PhoneActionState.COMPLETED -> require(evidence == completed)
        PhoneActionState.REMOVED -> require(accepted.isNotEmpty() && dispatched.isEmpty() && completed.isEmpty())
        PhoneActionState.REJECTED, PhoneActionState.FENCED_NO_EFFECT, PhoneActionState.DETAILS_REMOVED ->
            require(accepted.isEmpty() && dispatched.isEmpty() && completed.isEmpty())
    }
    val grantRevision = record.wireNumber("grant_revision")
    val recorded = record.wireNumber("recorded_at_ms")
    val updated = record.wireNumber("updated_at_ms")
    if (action == 14L) {
        require(dispatched.isEmpty() && record.wireNumber("expected_revision") > 0)
        if (state == PhoneActionState.COMPLETED) {
            val operation = record.wireHex("operation_id", 16)
            val subject = record.wireHex("subject_id", 16)
            require(accepted == phoneCloseEvidence("accepted", operation, subject))
            require(completed == phoneCloseEvidence("completed", operation, subject))
        }
    }
    require(action in 3..255 && grantRevision > 0 && updated >= recorded && (state !in setOf(PhoneActionState.QUEUED, PhoneActionState.REMOVED) || action == 3L) &&
        (state != PhoneActionState.DETAILS_REMOVED || action in 3L..9L || action == 51L))
    val replacement = record["replacement"]?.let { value ->
        val link = value.wireObject()
        if (action == 10L) link.wireKeys("target_turn_id")
        else {
            require(action == 11L)
            link.wireKeys("target_turn_id", "entry_id", "original_operation_id")
        }
        val target = link.wireHex("target_turn_id", 16)
        require(phoneControlHex(target, 16).any { it != 0.toByte() })
        val entry = if (action == 11L) link.wireHex("entry_id", 16) else null
        val original = if (action == 11L) link.wireHex("original_operation_id", 16) else null
        if (entry != null && original != null) {
            val payload = phoneControlReplacementDispatchPayload(target, entry, original)
            require(phoneControlHex(MessageDigest.getInstance("SHA-256").digest(payload)) == record.wireHex("payload_hash", 32))
        }
        PhoneReplacementLink(target, entry, original)
    }
    require((action == 10L || action == 11L) == (replacement != null))
    return PhoneActionRecord(record.wireHex("operation_id", 16), record.wireHex("receiver_identity", 32),
        record.wireHex("controller_id", 16), record.wireHex("subject_id", 16), action.toInt(),
        record.wireHex("payload_hash", 32), record.wireHex("grant_id", 16), grantRevision, record.wireHex("period_id", 16),
        record.wireNumber("expected_revision"), recorded, updated, state, evidence, accepted, dispatched, completed, replacement)
}

private fun parseQueue(value: Any): PhoneSessionQueue {
    val queue = value.wireObject()
    val required = setOf("revision", "paused", "uncertain", "entries")
    require(queue.keys.containsAll(required) && (queue.keys - required).all { it in setOf("active", "replacement", "stop") })
    fun entry(value: Any): PhoneQueueEntry {
        val fields = value.wireObject()
        fields.wireKeys("id", "text", "truncated")
        return PhoneQueueEntry(fields.wireHex("id", 16), fields.wireString("text", 512), fields.wireBoolean("truncated"))
    }
    val entries = queue.wireArray("entries").map { entry(requireNotNull(it)) }
    require(entries.size <= 20 && entries.map { it.id }.toSet().size == entries.size)
    val active = queue["active"]?.let {
        val fields = it.wireObject()
        fields.wireKeys("entry", "status")
        val status = fields.wireString("status")
        require(status in setOf("admitting", "dispatched", "not_sent", "uncertain"))
        PhoneQueueActive(entry(requireNotNull(fields["entry"])), status)
    }
    val replacement = queue["replacement"]?.let {
        val fields = it.wireObject()
        require(fields.keys == setOf("entry", "status", "cancellation") ||
            fields.keys == setOf("entry", "status", "cancellation", "target_turn_id", "phone_operation_id"))
        val status = fields.wireString("status")
        val cancellation = fields.wireString("cancellation")
        require(status in setOf("cancelling", "acknowledged", "admitting", "dispatched", "unsent", "uncertain"))
        require(cancellation in setOf("requesting", "requested", "acknowledged", "completed", "not_sent", "unknown"))
        val target = if ("target_turn_id" in fields) fields.wireHex("target_turn_id", 16) else null
        val operation = if ("phone_operation_id" in fields) fields.wireHex("phone_operation_id", 16) else null
        require(target != "00".repeat(16) && operation != "00".repeat(16))
        PhoneQueueReplacement(entry(requireNotNull(fields["entry"])), status, cancellation, target, operation)
    }
    val stop = queue["stop"]?.let {
        val fields = it.wireObject()
        fields.wireKeys("target_turn_id", "status")
        val target = fields.wireHex("target_turn_id", 16)
        val status = fields.wireString("status")
        require(target != "00".repeat(16) && status in setOf("requesting", "requested", "acknowledged", "completed", "failed", "not_sent", "unknown", "vetoed"))
        PhoneQueueStop(target, status)
    }
    require(active == null || entries.none { it.id == active.entry.id })
    require(replacement == null || entries.none { it.id == replacement.entry.id })
    return PhoneSessionQueue(queue.wireNumber("revision"), queue.wireBoolean("paused"), queue.wireBoolean("uncertain"),
        entries, active, replacement, stop)
}

private fun parseEntry(value: Any): PhoneControlEntry {
    val entry = value.wireObject()
    val seq = entry.wireNumber("seq")
    require(seq > 0)
    val truncated = entry.wireBoolean("truncated")
    return when (entry.wireString("kind")) {
        "thinking" -> {
            entry.wireKeys("kind", "seq", "text", "truncated")
            PhoneControlEntry.Thinking(seq, entry.wireString("text"), truncated)
        }
        "message" -> {
            entry.wireKeys("kind", "seq", "role", "text", "truncated")
            val role = entry.wireString("role")
            if (role !in setOf("user", "assistant")) throw UnsupportedReply()
            PhoneControlEntry.Message(seq, role, entry.wireString("text"), truncated)
        }
        "tool" -> {
            val status = entry.wireString("status")
            if (status !in setOf("pending", "in_progress", "completed", "failed", "cancelled", "unknown")) throw UnsupportedReply()
            val reason = if ("outcome" in entry) {
                entry.wireKeys("kind", "seq", "id", "title", "status", "content", "truncated", "outcome", "reason")
                require(status == "failed" && entry.wireString("outcome") == "denied")
                entry.wireString("reason").also {
                    require(it.isNotBlank() && it.codePointCount(0, it.length) <= 73 && it.none(Char::isISOControl))
                }
            } else {
                entry.wireKeys("kind", "seq", "id", "title", "status", "content", "truncated")
                null
            }
            PhoneControlEntry.Tool(seq, entry.wireString("id"), entry.wireString("title"), status,
                entry.wireString("content"), truncated, reason)
        }
        "question" -> {
            entry.wireKeys("kind", "seq", "request_id", "question", "options", "mode", "multi_select", "truncated")
            val options = entry.wireArray("options").map { item ->
                val option = requireNotNull(item).wireObject()
                option.wireKeys("label", "description", "preview")
                PhoneControlOption(option.wireString("label"), option.wireString("description"), option.wireString("preview"))
            }
            val mode = entry.wireString("mode")
            if (mode !in setOf("default", "plan")) throw UnsupportedReply()
            PhoneControlEntry.Question(seq, entry.wireString("request_id"), entry.wireString("question"), options, entry.wireBoolean("multi_select"), truncated, mode)
        }
        "plan" -> {
            entry.wireKeys("kind", "seq", "request_id", "text", "truncated")
            PhoneControlEntry.Plan(seq, entry.wireString("request_id"), entry.wireString("text"), truncated)
        }
        else -> throw UnsupportedReply()
    }
}

/** Strict UTF-8 and closed JSON structure shared by the read and wake endpoints. */
internal fun readWireObject(bytes: ByteArray): Map<String, Any> {
    val decoder = Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
        .onUnmappableCharacter(CodingErrorAction.REPORT)
    val text = decoder.decode(ByteBuffer.wrap(bytes)).toString()
    return JsonReader(StringReader(text)).use { reader ->
        reader.isLenient = false
        val value = readWireValue(reader, 0).wireObject()
        require(reader.peek() == JsonToken.END_DOCUMENT) { "trailing value" }
        value
    }
}

private fun parseSessionSummary(row: Map<String, Any>): PhoneControlSessionSummary {
    val optional = setOf("local_id", "session_id", "unread_turn_id", "failure", "failure_resets_at")
    require(row.keys - optional == setOf("subject_id", "name", "agent", "project", "status", "truncated", "name_truncated"))
    val subject = row.wireHex("subject_id", 16).also { require(it != "00".repeat(16)) }
    val name = row.wireString("name", 512)
    val agent = row.wireString("agent", 512).also { require(it.isNotEmpty()) }
    val project = row.wireString("project", 512).also { require(it.startsWith("/")) }
    val status = row.wireString("status")
    if (status !in setOf("starting", "ready", "admitting", "configuring", "preparing", "prompting",
            "running", "waiting_permission", "cancelling", "disposing", "error")) throw UnsupportedReply()
    val truncated = row.wireBoolean("truncated")
    val nameTruncated = row.wireBoolean("name_truncated")
    require(!nameTruncated || truncated)
    val localId = row["local_id"]?.let {
        row.wireString("local_id").also { require(it.matches(Regex("session-[1-9][0-9]{0,5}"))) }
    }
    val sessionId = row["session_id"]?.let {
        row.wireString("session_id").also { require(it.startsWith("$agent/") && it.length > agent.length + 1) }
    }
    val unread = row["unread_turn_id"]?.let {
        row.wireHex("unread_turn_id", 16).also { require(it != "00".repeat(16) && status != "disposing") }
    }
    val failure = row["failure"]?.let {
        row.wireString("failure").also { if (it !in setOf("error", "usage_limit", "warning")) throw UnsupportedReply() }
    }
    val failureResetsAt = row["failure_resets_at"]?.let { row.wireNumber("failure_resets_at").also(::requireValidFailureReset) }
    require(failureResetsAt == null || failure == "usage_limit")
    return PhoneControlSessionSummary(subject, name, agent, project, status, truncated, nameTruncated, sessionId, unread, failure,
        localId, failureResetsAt)
}

private fun requireValidFailureReset(value: Long) {
    require(value in 1..253402300799L)
}

/** Also check the rendered window, since pagination can remove an entry after decoding. */
internal fun PhoneControlReply.SessionPage.hasIntactAnswer(): Boolean {
    if (unreadTurnId == null || answerSeq == null) return false
    val answer = entries.singleOrNull { it.seq == answerSeq } as? PhoneControlEntry.Message ?: return false
    return answer.role == "assistant" && !answer.truncated && answer.text.isNotEmpty()
}

/** Read only the stored v2 subset. Live controls and receipt fields are never accepted here. */
internal fun parsePhoneOfflinePage(bytes: ByteArray): PhoneControlReply.SessionPage? =
    decodePhoneReply(bytes, offline = true) as? PhoneControlReply.SessionPage

internal fun parsePhoneControlReply(bytes: ByteArray): PhoneControlReply = decodePhoneReply(bytes, offline = false)

private fun decodePhoneReply(bytes: ByteArray, offline: Boolean): PhoneControlReply {
    if (bytes.size > 262_144) return PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED)
    return try {
        val fields = readWireObject(bytes)
        fun string(name: String): String = fields.wireString(name)
        fun number(name: String): Long = fields[name] as? Long ?: throw IllegalArgumentException("invalid $name")
        fun hex(name: String, size: Int): String = string(name).also { phoneControlHex(it, size) }
        fun keys(vararg names: String) = require(fields.keys == names.toSet() + setOf("v", "type")) { "invalid fields" }
        val type = string("type")
        val version = when (type) {
            "session_page" -> if (offline) 2L else 5L
            "session_list" -> 4L
            "controller_list", "action_excluded", "action_history", "action_history_page", "enrollment_pending", "enrollment_ended" -> 2L
            else -> 1L
        }
        if (number("v") != version) throw UnsupportedReply()
        when (type) {
            "notification_check" -> {
                keys("request_id", "cleared")
                val cleared = mutableMapOf<WakeReference, PhoneControlTarget>()
                val references = mutableSetOf<String>()
                for (raw in fields.wireArray("cleared")) {
                    val row = requireNotNull(raw).wireObject()
                    row.wireKeys("generation", "reference", "controller_id", "subject_id")
                    fun id(name: String) = row.wireHex(name, 16).also { require(it != "00".repeat(16)) }
                    val wake = WakeReference(row.wireNumber("generation"), id("reference"))
                    require(wake.generation > 0 && references.add(wake.reference))
                    cleared[wake] = PhoneControlTarget(id("controller_id"), id("subject_id"))
                }
                PhoneControlReply.NotificationCheck(hex("request_id", 16), cleared)
            }
            "notification_target" -> {
                keys("request_id", "controller_id", "subject_id")
                val target = PhoneControlTarget(hex("controller_id", 16), hex("subject_id", 16))
                require(target.controllerId != "00".repeat(16) && target.subjectId != "00".repeat(16))
                PhoneControlReply.NotificationTarget(hex("request_id", 16), target)
            }
            "attention_recorded_results" -> {
                keys("request_id", "generation", "items")
                val items = fields.wireArray("items").map { raw ->
                    val row = requireNotNull(raw).wireObject()
                    row.wireKeys("subject_id", "source_operation_id", "connection_id", "agent", "evidence_digest", "text")
                    fun id(name: String) = row.wireString(name).also { value ->
                        require(validCanonicalUuid(value) && value != "00000000-0000-0000-0000-000000000000")
                    }
                    val agent = row.wireString("agent", 256).also { require(it.isNotBlank() && it.none { char -> char.isISOControl() }) }
                    val text = row.wireString("text", 65_536).also { require(it.isNotEmpty()) }
                    PhoneRecordedAttention(id("subject_id"), id("source_operation_id"), id("connection_id"), agent,
                        row.wireHex("evidence_digest", 32), text)
                }
                require(items.map { it.subjectId to it.sourceOperationId }.toSet().size == items.size)
                PhoneControlReply.AttentionRecorded(hex("request_id", 16), number("generation"), items)
            }
            "attention_seen" -> {
                keys("request_id", "generation", "cleared")
                val cleared = number("cleared").also { require(it in 1..50) }
                PhoneControlReply.AttentionSeen(hex("request_id", 16), number("generation"), cleared)
            }
            "attention_dismissed" -> {
                keys("request_id", "generation", "dismissed")
                PhoneControlReply.AttentionDismissed(hex("request_id", 16), number("generation"), number("dismissed"))
            }
            "voice_history" -> {
                keys("operation_id", "records", "next_after")
                val rows = fields.wireArray("records").map { item ->
                    val row = requireNotNull(item).wireObject()
                    row.wireKeys("id", "controller", "subject", "project", "agent", "has_result", "state", "failure")
                    val id = row.wireString("id").also { phoneControlUuidBytes(it) }
                    val target = PhoneControlTarget(row.wireHex("controller", 16), row.wireHex("subject", 16))
                    require(target.controllerId != "00".repeat(16) && target.subjectId != "00".repeat(16))
                    val state = row.wireString("state")
                    require(state in setOf("pending", "running", "retrying", "completed", "failed", "cancelled"))
                    val failure = row.wireString("failure", 1024)
                    require(failure.isEmpty() || state in setOf("failed", "retrying"))
                    PhoneVoiceRow(id, target, row.wireString("project", 512), row.wireString("agent", 512), row.wireBoolean("has_result"), state, failure)
                }
                require(rows.zipWithNext().all { (left, right) -> left.id < right.id })
                val next = string("next_after")
                if (next.isNotEmpty()) require(rows.lastOrNull()?.id == next)
                PhoneControlReply.VoiceHistory(hex("operation_id", 16), rows, next)
            }
            "voice_result" -> {
                keys("operation_id", "id", "receiver", "controller", "subject", "project", "agent", "draft", "revision", "offset", "next_offset", "total_bytes", "text")
                val id = string("id").also { phoneControlUuidBytes(it) }
                val target = PhoneControlTarget(hex("controller", 16), hex("subject", 16))
                require(target.controllerId != "00".repeat(16) && target.subjectId != "00".repeat(16))
                val offset = number("offset")
                val next = number("next_offset")
                val total = number("total_bytes")
                require(offset in 0..64L * 1024 * 1024 && next in 0..64L * 1024 * 1024 && total in 1..64L * 1024 * 1024)
                PhoneControlReply.VoiceResult(hex("operation_id", 16), id, hex("receiver", 32), target,
                    fields.wireString("project", 512), fields.wireString("agent", 512), hex("draft", 32), hex("revision", 32),
                    offset.toInt(), next.toInt(), total.toInt(), fields.wireString("text", 32 * 1024))
            }
            "error" -> {
                keys("code")
                val code = PhoneControlOutcome.entries.firstOrNull { it.name.lowercase() == string("code") }
                    ?: throw UnsupportedReply()
                PhoneControlReply.Failure(code)
            }
            "enrollment_offer" -> {
                keys("enrollment_id", "matching_code", "receiver_identity", "expires_at_ms")
                val code = string("matching_code")
                require(code.length == 8 && code.all { it in '0'..'9' })
                PhoneControlReply.Offer(hex("enrollment_id", 16), code, hex("receiver_identity", 32), number("expires_at_ms"))
            }
            "enrollment_ended" -> {
                keys("enrollment_id", "reason")
                val reason = requireNotNull(EnrollmentEnd.entries.singleOrNull { it.name.lowercase() == string("reason") })
                PhoneControlReply.EndedOffer(hex("enrollment_id", 16), reason)
            }
            "enrollment_pending" -> {
                keys("enrollment_id", "matching_code", "enrolled_key_hash", "read_key_hash")
                val code = string("matching_code")
                require(code.length == 8 && code.all { it in '0'..'9' })
                val act = hex("enrolled_key_hash", 32)
                val read = hex("read_key_hash", 32)
                require(act != read)
                PhoneControlReply.Pending(hex("enrollment_id", 16), code, act, read)
            }
            "enrollment_granted" -> {
                keys("enrollment_id", "grant_id", "grant_revision", "enrolled_key_hash", "receiver_identity", "read_key_hash")
                val revision = number("grant_revision")
                require(revision > 0)
                val keyHash = hex("enrolled_key_hash", 32)
                val readKeyHash = hex("read_key_hash", 32)
                require(keyHash != readKeyHash)
                PhoneControlReply.Granted(hex("enrollment_id", 16), hex("grant_id", 16), revision,
                    keyHash, hex("receiver_identity", 32), readKeyHash)
            }
            "challenge" -> {
                keys("grant_id", "grant_revision", "receiver_identity", "challenge_id", "challenge", "expires_at_ms")
                val revision = number("grant_revision")
                require(revision > 0)
                PhoneControlReply.Challenge(hex("grant_id", 16), revision, hex("receiver_identity", 32),
                    hex("challenge_id", 16), hex("challenge", 32), number("expires_at_ms"))
            }
            "unlocked" -> {
                val required = setOf("v", "type", "grant_id", "grant_revision", "period_id", "idle_expires_at_ms", "absolute_expires_at_ms")
                require(fields.keys == required || fields.keys == required + "send_supported")
                val sendSupported = if ("send_supported" in fields) fields.wireBoolean("send_supported") else null
                val revision = number("grant_revision")
                require(revision > 0)
                val idle = number("idle_expires_at_ms")
                val absolute = number("absolute_expires_at_ms")
                require(idle <= absolute)
                PhoneControlReply.Unlocked(hex("grant_id", 16), revision, hex("period_id", 16), idle, absolute, sendSupported)
            }
            "ended" -> {
                keys("period_id")
                PhoneControlReply.Ended(hex("period_id", 16))
            }
            "session_settings" -> {
                val required = setOf("v", "type", "controller_id", "subject_id", "operation_id", "revision", "options")
                require(fields.keys == required || fields.keys == required + "turn")
                val revision = number("revision")
                require(revision > 0)
                val options = fields.wireArray("options").map { item ->
                    val option = requireNotNull(item).wireObject()
                    option.wireKeys("category", "name", "choices", "selected")
                    val name = option.wireString("name", 256)
                    fun validLabel(value: String) = value.isNotEmpty() && validWireString(value, 256) &&
                        value.none { it.code < 32 || it.code == 127 }
                    val choices = option.wireArray("choices").map {
                        (it as? String ?: throw IllegalArgumentException("invalid choice")).also { label -> require(validLabel(label)) }
                    }
                    val selected = option.wireNumber("selected")
                    require(validLabel(name) && choices.size in 1..50 && choices.distinct().size == choices.size &&
                        selected in 1..choices.size.toLong())
                    PhoneSettingChoice(option.wireString("category"), name, choices, selected.toInt())
                }
                val ranks = options.map { listOf("model", "thought_level", "mode").indexOf(it.category) }
                require(options.size <= 3 && ranks.all { it >= 0 } && ranks.zipWithNext().all { (a, b) -> a < b })
                val turn = if ("turn" in fields) {
                    val value = requireNotNull(fields["turn"]).wireObject()
                    value.wireKeys("id", "settings")
                    val id = value.wireHex("id", 16)
                    require(id != "00".repeat(16))
                    PhoneTurnSettings(id, parseSessionSettings(requireNotNull(value["settings"])))
                } else null
                PhoneControlReply.SessionSettings(hex("controller_id", 16), hex("subject_id", 16),
                    hex("operation_id", 16), revision, options, turn)
            }
            "answer_seen" -> {
                keys("controller_id", "subject_id", "operation_id", "turn_id", "revision")
                fun id(name: String) = hex(name, 16).also { require(it != "00".repeat(16)) }
                PhoneControlReply.AnswerSeen(id("controller_id"), id("subject_id"), id("operation_id"),
                    id("turn_id"), number("revision").also { require(it > 0) })
            }
            "session_page", "saved_session_page" -> {
                require(offline || type == "session_page")
                val legacy = offline && type == "session_page"
                val required = setOf("v", "type", "controller_id", "subject_id", "operation_id", "revision", "status", "entries", "next_before", "complete", "source")
                val optional = if (legacy) emptySet() else if (offline) setOf("exchange_user")
                    else setOf("exchange_user", "operate_sessions", "settings", "project_path", "context", "limits", "current_permission",
                    "current_interactions", "queue", "stop_turn_id", "unread_turn_id", "answer_seq", "failure", "failure_resets_at")
                require(fields.keys.containsAll(required) && optional.containsAll(fields.keys - required))
                val unread = if ("unread_turn_id" in fields) hex("unread_turn_id", 16).also {
                    require(it != "00".repeat(16))
                } else null
                val failure = if ("failure" in fields) string("failure").also {
                    require(it in setOf("error", "usage_limit", "warning"))
                } else null
                val failureResetsAt = fields["failure_resets_at"]?.let { fields.wireNumber("failure_resets_at").also(::requireValidFailureReset) }
                require(failureResetsAt == null || failure == "usage_limit")
                val answer = if ("answer_seq" in fields) number("answer_seq") else null
                val settings = if ("settings" in fields) {
                    parseSessionSettings(requireNotNull(fields["settings"]))
                } else PhoneSessionSettings()
                val revision = number("revision")
                require(revision > 0)
                val status = string("status")
                if (status !in setOf("starting", "ready", "admitting", "configuring", "preparing", "prompting", "running", "waiting_permission", "cancelling", "disposing", "error")) throw UnsupportedReply()
                val stopTurnId = if ("stop_turn_id" in fields) fields.wireHex("stop_turn_id", 16).also {
                    require(it != "00".repeat(16) && status in setOf("admitting", "preparing", "prompting", "running", "waiting_permission", "cancelling"))
                } else null
                val permission = if ("current_permission" in fields) {
                    require(status == "waiting_permission")
                    parsePermission(requireNotNull(fields["current_permission"]).wireObject())
                } else null
                val projectPath = fields["project_path"]?.let {
                    fields.wireString("project_path").also { require(it.startsWith("/") && it.toByteArray().size > 512) }
                }
                val context = fields["context"]?.let(::parseContext)
                val limits = if (offline) null else parseLimits(requireNotNull(fields["limits"]))
                val entries = fields.wireArray("entries").map { parseEntry(requireNotNull(it)) }
                require(entries.zipWithNext().all { (left, right) -> left.seq < right.seq })
                val currentInteractions = if ("current_interactions" in fields) {
                    val value = requireNotNull(fields["current_interactions"]).wireObject()
                    value.wireKeys("entries", "incomplete")
                    val current = value.wireArray("entries").map { parseEntry(requireNotNull(it)) }
                    val incomplete = value.wireBoolean("incomplete")
                    require(current.all { it is PhoneControlEntry.Question || it is PhoneControlEntry.Plan })
                    require(current.zipWithNext().all { (left, right) -> left.seq < right.seq })
                    require(incomplete || current.isNotEmpty() && current.none { it.truncated })
                    require(current.all { item -> entries.firstOrNull { it.seq == item.seq }?.let { it == item } != false })
                    PhoneCurrentInteractions(current, incomplete)
                } else null
                val nextBefore = number("next_before")
                require(nextBefore == 0L || entries.isEmpty() || nextBefore <= entries.first().seq)
                val source = requireNotNull(fields["source"]).wireObject()
                source.wireKeys("replay", "archive", "redaction", "missing", "truncated")
                val replay = source.wireString("replay")
                val archive = source.wireString("archive")
                val redaction = source.wireString("redaction")
                if (replay !in setOf("unverified", "not_applicable") || archive != "unavailable" ||
                    redaction !in setOf("present", "unknown")) throw UnsupportedReply()
                val details = PhoneHistorySource(replay, archive, redaction, source.wireBoolean("missing"), source.wireBoolean("truncated"))
                val prompt = fields["exchange_user"]?.let { parseEntry(it) }
                require(prompt == null || prompt is PhoneControlEntry.Message && prompt.role == "user" &&
                    prompt.seq < nextBefore && entries.size < 50 &&
                    entries.none { it is PhoneControlEntry.Message && it.role == "user" })
                require(!legacy || entries.none { it is PhoneControlEntry.Thinking })
                require(details.truncated || prompt?.truncated != true && entries.none { it.truncated })
                require(nextBefore == 0L || details.missing || entries.firstOrNull()?.seq == nextBefore)
                val complete = fields.wireBoolean("complete")
                require(!complete || replay == "not_applicable" && redaction == "unknown" && !details.missing && !details.truncated)
                require(!complete || permission?.incomplete != true)
                require(!complete || currentInteractions?.incomplete != true)
                val queue = fields["queue"]?.let { parseQueue(it) }
                require(!complete || queue == null || (queue.entries.none { it.truncated } &&
                    queue.active?.entry?.truncated != true && queue.replacement?.entry?.truncated != true))
                PhoneControlReply.SessionPage(hex("controller_id", 16), hex("subject_id", 16), hex("operation_id", 16), revision,
                    status, entries, nextBefore, complete, details, settings, permission, currentInteractions,
                    queue, stopTurnId, "operate_sessions" in fields && fields.wireBoolean("operate_sessions"),
                    unread, answer, failure, failureResetsAt, prompt, context, limits, projectPath).also { require(answer == null || it.hasIntactAnswer()) }
            }
            "controller_list" -> {
                keys("operation_id", "controllers", "next_after", "editor_state", "roster_stamp")
                val state = PhoneEditorState.entries.firstOrNull { it.name.lowercase() == string("editor_state") }
                    ?: throw UnsupportedReply()
                val stamp = hex("roster_stamp", 16).also { require(it != "00".repeat(16)) }
                val controllers = fields.wireArray("controllers").map { item ->
                    (item as? String ?: throw IllegalArgumentException("invalid controller")).also {
                        phoneControlHex(it, 16)
                        require(it != "00".repeat(16))
                    }
                }
                require((state == PhoneEditorState.RUNNING) == controllers.isNotEmpty())
                require(controllers.zipWithNext().all { (left, right) -> left < right })
                val next = string("next_after")
                if (next.isNotEmpty()) {
                    phoneControlHex(next, 16)
                    require(controllers.lastOrNull() == next)
                }
                PhoneControlReply.ControllerList(hex("operation_id", 16), controllers, next, state, stamp)
            }
            "session_list" -> {
                keys("controller_id", "operation_id", "sessions", "next_after", "list_revision", "unchecked", "hidden_count", "operate_sessions")
                val controller = hex("controller_id", 16)
                require(controller != "00".repeat(16))
                val revision = number("list_revision").also { require(it > 0) }
                val sessions = fields.wireArray("sessions").map { parseSessionSummary(requireNotNull(it).wireObject()) }
                require(sessions.zipWithNext().all { (left, right) -> left.subjectId < right.subjectId })
                val next = string("next_after")
                if (next.isNotEmpty()) {
                    phoneControlHex(next, 16)
                    require(sessions.lastOrNull()?.subjectId == next)
                }
                val hidden = number("hidden_count").also { require(it in 0..65535) }
                PhoneControlReply.SessionList(controller, hex("operation_id", 16), sessions, next, revision,
                    fields.wireBoolean("unchecked"), hidden.toInt(), fields.wireBoolean("operate_sessions"))
            }
            "selection_list" -> {
                keys("controller_id", "operation_id", "agents", "projects", "next_after", "operate_sessions")
                val controller = hex("controller_id", 16)
                require(controller != "00".repeat(16))
                val agents = fields.wireArray("agents").map { item ->
                    (item as? String ?: throw IllegalArgumentException("invalid agent")).also {
                        require(it.isNotEmpty() && validWireString(it, 512))
                    }
                }
                require(agents.size <= 50 && agents.toSet().size == agents.size)
                val projects = fields.wireArray("projects").map { item ->
                    val row = requireNotNull(item).wireObject()
                    row.wireKeys("id", "path")
                    val id = row.wireHex("id", 16)
                    val path = row.wireString("path", 512)
                    require(id != "00".repeat(16) && path.startsWith("/"))
                    PhoneSelectionProject(id, path)
                }
                require(projects.size <= 50 && projects.zipWithNext().all { (left, right) -> left.id < right.id })
                val next = string("next_after")
                if (next.isNotEmpty()) {
                    phoneControlHex(next, 16)
                    require(projects.lastOrNull()?.id == next)
                }
                PhoneControlReply.SelectionList(controller, hex("operation_id", 16), agents, projects, next,
                    fields.wireBoolean("operate_sessions"))
            }
            "action_excluded" -> {
                keys("request_id", "operation_id", "receiver_identity", "at_ms", "evidence")
                PhoneControlReply.ActionExcluded(hex("request_id", 16), hex("operation_id", 16),
                    hex("receiver_identity", 32), number("at_ms"), hex("evidence", 32))
            }
            "action_history" -> {
                keys("request_id", "record")
                PhoneControlReply.ActionHistory(hex("request_id", 16), parseActionRecord(requireNotNull(fields["record"])))
            }
            "action_history_page" -> {
                keys("request_id", "records", "next_after")
                val records = fields.wireArray("records").map { parseActionRecord(requireNotNull(it)) }
                require(records.zipWithNext().all { (left, right) -> left.operationId < right.operationId })
                val next = string("next_after")
                if (next.isNotEmpty()) {
                    phoneControlHex(next, 16)
                    require(records.isNotEmpty() && next == records.last().operationId)
                }
                PhoneControlReply.ActionHistoryPage(hex("request_id", 16), records, next)
            }
            else -> throw UnsupportedReply()
        }
    } catch (_: UnsupportedReply) {
        PhoneControlReply.Failure(PhoneControlOutcome.UNSUPPORTED)
    } catch (_: CharacterCodingException) {
        PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED)
    } catch (_: IOException) {
        PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED)
    } catch (_: IllegalArgumentException) {
        PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED)
    } catch (_: IllegalStateException) {
        PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED)
    }
}

private fun validWireString(value: String, maxBytes: Int): Boolean {
    if (value.toByteArray(Charsets.UTF_8).size > maxBytes || '\u0000' in value) return false
    var index = 0
    while (index < value.length) {
        val character = value[index++]
        if (Character.isHighSurrogate(character)) {
            if (index == value.length || !Character.isLowSurrogate(value[index++])) return false
        } else if (Character.isLowSurrogate(character)) return false
    }
    return true
}

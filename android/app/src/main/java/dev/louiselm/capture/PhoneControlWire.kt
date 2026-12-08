package dev.louiselm.capture

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.security.MessageDigest
import java.util.UUID
import org.json.JSONObject
import org.json.JSONException

private const val MAX_WIRE_INTEGER = 9_007_199_254_740_991L
private val TRANSCRIPT_PREFIX = "louiselm-phone-control\u0000".toByteArray(Charsets.US_ASCII)

internal fun phoneControlHex(text: String, size: Int = -1): ByteArray {
    require(text.length % 2 == 0 && (size < 0 || text.length == size * 2)) { "invalid hex length" }
    require(text.all { it in '0'..'9' || it in 'a'..'f' }) { "invalid hex encoding" }
    return ByteArray(text.length / 2) { index -> text.substring(index * 2, index * 2 + 2).toInt(16).toByte() }
}

internal fun phoneControlHex(bytes: ByteArray): String = bytes.joinToString("") { "%02x".format(it) }

internal fun phoneControlReadPayload(before: Long, limit: Int): ByteArray {
    require(before in 0..MAX_WIRE_INTEGER && limit in 1..50) { "invalid read range" }
    return ByteBuffer.allocate(10).putLong(before).putShort(limit.toShort()).array()
}

internal fun phoneControlDiscoveryPayload(after: String?, limit: Int): ByteArray {
    require(limit in 1..50) { "invalid discovery limit" }
    return (after?.let { phoneControlHex(it, 16) } ?: ByteArray(16)) + byteArrayOf(limit.toByte())
}

internal fun phoneControlCreatePayload(project: String, agent: String): ByteArray {
    val id = phoneControlHex(project, 16)
    require(id.any { it != 0.toByte() }) { "invalid project identity" }
    val text = phoneControlSendPayload(agent)
    require(text.size <= 513) { "Agent name is too large" }
    return byteArrayOf(1) + id + text.copyOfRange(1, text.size)
}

internal fun phoneControlRunIdBytes(value: String): ByteArray {
    val id = UUID.fromString(value)
    require(id.toString() == value) { "invalid Run UUID" }
    return ByteBuffer.allocate(16).putLong(id.mostSignificantBits).putLong(id.leastSignificantBits).array()
}

internal fun phoneAttentionDismissPayload(operationId: String?): ByteArray {
    if (operationId == null) return byteArrayOf(2)
    val id = phoneControlRunIdBytes(operationId)
    require(id.any { it != 0.toByte() }) { "invalid Attention operation" }
    return byteArrayOf(1) + id
}

internal fun phoneAttentionSeenPayload(items: List<PhoneRecordedAttention>): ByteArray {
    require(items.size in 1..50 && items.map { it.subjectId to it.sourceOperationId }.toSet().size == items.size)
    return ByteArrayOutputStream().apply {
        write(1); write(items.size)
        for (item in items) {
            for (id in listOf(item.subjectId, item.sourceOperationId, item.connectionId)) {
                val bytes = phoneControlRunIdBytes(id)
                require(bytes.any { it != 0.toByte() })
                write(bytes)
            }
            write(phoneControlHex(item.evidenceDigest, 32))
        }
    }.toByteArray()
}

internal fun phoneVoiceHistoryPayload(after: String?, limit: Int): ByteArray {
    require(limit in 1..50)
    return (if (after == null) byteArrayOf(0) + ByteArray(16) else byteArrayOf(1) + phoneControlRunIdBytes(after)) + byteArrayOf(limit.toByte())
}

internal fun phoneVoiceResultPayload(id: String, offset: Int): ByteArray {
    require(offset in 0..64 * 1024 * 1024)
    return phoneControlRunIdBytes(id) + ByteBuffer.allocate(4).putInt(offset).array()
}

internal fun phoneControlRunCursor(after: String?): ByteArray =
    if (after == null) ByteArray(17) else byteArrayOf(1) + phoneControlRunIdBytes(after)

internal fun phoneControlRunSessionPayload(runId: String, ownerId: String, revision: Long, before: Long, limit: Int): ByteArray {
    val run = phoneControlRunIdBytes(runId)
    val owner = phoneControlHex(ownerId, 16)
    require(run.any { it != 0.toByte() } && owner.any { it != 0.toByte() } && revision in 1L..MAX_WIRE_INTEGER) {
        "invalid Run owner"
    }
    return byteArrayOf(1) + run + owner + ByteBuffer.allocate(8).putLong(revision).array() + phoneControlReadPayload(before, limit)
}

internal fun phoneControlHistoryPagePayload(after: String?, limit: Int): ByteArray {
    require(limit in 1..50) { "invalid history limit" }
    return if (after == null) byteArrayOf(1, limit.toByte())
    else byteArrayOf(2) + phoneControlHex(after, 16) + byteArrayOf(limit.toByte())
}

internal fun phoneControlHistoryRecordPayload(operationId: String): ByteArray =
    byteArrayOf(0) + phoneControlHex(operationId, 16)

internal fun phoneControlSendPayload(text: String): ByteArray {
    require(text.isNotEmpty() && '\u0000' !in text) { "invalid Send text" }
    val encoded = try {
        Charsets.UTF_8.newEncoder().onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT).encode(CharBuffer.wrap(text))
    } catch (_: CharacterCodingException) {
        throw IllegalArgumentException("invalid Send text")
    }
    require(encoded.remaining() <= 4095) { "Send text is too large" }
    return byteArrayOf(1) + ByteArray(encoded.remaining()).also { encoded.get(it) }
}

internal fun phoneControlReplacementPayload(target: String, text: String): ByteArray {
    val turn = phoneControlHex(target, 16)
    val encoded = phoneControlSendPayload(text)
    require(turn.any { it != 0.toByte() } && encoded.size <= 4080) { "invalid replacement" }
    return byteArrayOf(1) + turn + encoded.copyOfRange(1, encoded.size)
}

internal fun phoneControlReplacementDispatchPayload(target: String, entry: String, operation: String): ByteArray {
    val ids = listOf(target, entry, operation).map { phoneControlHex(it, 16) }
    require(ids.all { id -> id.any { it != 0.toByte() } }) { "invalid replacement identity" }
    return byteArrayOf(1) + ids[0] + ids[1] + ids[2]
}

internal fun phoneControlQueuePayload(action: Int, entryId: String = "00".repeat(16), position: Int = 0, text: String = ""): ByteArray {
    require(action in 5..8) { "invalid queue action" }
    val id = phoneControlHex(entryId, 16)
    return when (action) {
        5 -> byteArrayOf(1) + id
        6 -> byteArrayOf(1) + id + ByteBuffer.allocate(2).putShort(position.toShort()).array().also { require(position in 1..65535) }
        7 -> byteArrayOf(1) + id + phoneControlSendPayload(text).copyOfRange(1, phoneControlSendPayload(text).size)
        else -> byteArrayOf(1)
    }
}

internal fun phoneControlAnswerPayload(sequence: Long, option: Int): ByteArray {
    require(sequence in 1..MAX_WIRE_INTEGER && option in 1..50) { "invalid Answer choice" }
    return ByteBuffer.allocate(10).put(1).putLong(sequence).put(option.toByte()).array()
}

internal fun phoneControlSettingPayload(option: Int, choice: Int): ByteArray {
    require(option in 1..3 && choice in 1..50) { "invalid setting choice" }
    return byteArrayOf(1, option.toByte(), choice.toByte())
}

internal fun phoneControlInteractionPayload(sequence: Long, response: JSONObject): ByteArray {
    require(sequence in 1..MAX_WIRE_INTEGER) { "invalid interaction sequence" }
    val encoded = phoneControlSendPayload(response.toString())
    val json = encoded.copyOfRange(1, encoded.size)
    val payload = ByteBuffer.allocate(9 + json.size).put(2).putLong(sequence).put(json).array()
    require(payload.size <= 4096) { "interaction answer is too large" }
    return payload
}

private fun ByteArrayOutputStream.field(value: String, size: Int) = write(phoneControlHex(value, size))
private fun ByteArrayOutputStream.number(value: Long) {
    require(value in 0..MAX_WIRE_INTEGER) { "invalid wire integer" }
    write(ByteBuffer.allocate(8).putLong(value).array())
}

internal class PhoneControlProof(
    val grantId: String,
    val grantRevision: Long,
    val enrolledKeyHash: String,
    val receiverIdentity: String,
    val challengeId: String,
    val challenge: String,
    val workingKey: String,
) {
    fun transcript(): ByteArray = ByteArrayOutputStream().apply {
        write(TRANSCRIPT_PREFIX)
        write(byteArrayOf(1, 1))
        field(grantId, 16)
        number(grantRevision)
        field(enrolledKeyHash, 32)
        field(receiverIdentity, 32)
        field(challengeId, 16)
        field(challenge, 32)
        require(workingKey.startsWith("04")) { "invalid working key" }
        field(workingKey, 65)
    }.toByteArray()

    fun json(signature: ByteArray): JSONObject {
        transcript() // Validate all signed fields before constructing the request.
        require(signature.size in 8..72) { "invalid signature" }
        return JSONObject().put("grant_id", grantId).put("grant_revision", grantRevision)
            .put("enrolled_key_hash", enrolledKeyHash).put("receiver_identity", receiverIdentity)
            .put("challenge_id", challengeId).put("challenge", challenge).put("working_key", workingKey)
            .put("signature", phoneControlHex(signature))
    }
}

internal class PhoneControlRequest(
    val grantId: String,
    val grantRevision: Long,
    val periodId: String,
    val receiverIdentity: String,
    val controllerId: String,
    val subjectId: String,
    payload: ByteArray,
    val operationId: String,
    val expectedRevision: Long,
    val interaction: Boolean,
    val action: Int = 1,
) {
    private val payload = payload.copyOf()
    val payloadHash = phoneControlHex(MessageDigest.getInstance("SHA-256").digest(this.payload))

    init {
        when (action) {
            1 -> {
                require(this.payload.size == 10) { "invalid read payload" }
                val decoded = ByteBuffer.wrap(this.payload)
                phoneControlReadPayload(decoded.long, decoded.short.toInt() and 0xffff)
            }
            2 -> {
                require(!interaction && expectedRevision == 0L) { "history is observation only" }
                when (this.payload.firstOrNull()?.toInt()) {
                    0 -> require(this.payload.size == 17) { "invalid history lookup" }
                    1, 2 -> {
                        require((this.payload.size == 2 && this.payload[0].toInt() == 1 ||
                            this.payload.size == 18 && this.payload[0].toInt() == 2) &&
                            this.payload.last().toInt() in 1..50 && controllerId == "00".repeat(16) &&
                            subjectId == "00".repeat(16)) { "invalid history page" }
                    }
                    else -> throw IllegalArgumentException("invalid history payload")
                }
            }
            3 -> {
                require(interaction && expectedRevision > 0 && controllerId != "00".repeat(16) &&
                    subjectId != "00".repeat(16) && this.payload.size in 2..4096 && this.payload[0].toInt() == 1) {
                    "invalid Send request"
                }
                val text = try {
                    Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                        .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(this.payload, 1, this.payload.size - 1)).toString()
                } catch (_: CharacterCodingException) {
                    throw IllegalArgumentException("invalid Send text")
                }
                require(phoneControlSendPayload(text).contentEquals(this.payload)) { "invalid Send text" }
            }
            4 -> {
                require(interaction && expectedRevision > 0 && controllerId != "00".repeat(16) &&
                    subjectId != "00".repeat(16) && this.payload.size in 10..4096) {
                    "invalid Answer request"
                }
                val decoded = ByteBuffer.wrap(this.payload, 1, this.payload.size - 1)
                val sequence = decoded.long
                when (this.payload[0].toInt()) {
                    1 -> {
                        require(this.payload.size == 10)
                        phoneControlAnswerPayload(sequence, decoded.get().toInt() and 0xff)
                    }
                    2 -> {
                        val json = try {
                            Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                                .onUnmappableCharacter(CodingErrorAction.REPORT).decode(decoded).toString()
                        } catch (_: CharacterCodingException) {
                            throw IllegalArgumentException("invalid interaction answer")
                        }
                        try { JSONObject(json) } catch (_: JSONException) {
                            throw IllegalArgumentException("invalid interaction answer")
                        }
                        require(sequence in 1..MAX_WIRE_INTEGER)
                    }
                    else -> throw IllegalArgumentException("invalid Answer version")
                }
            }
            5, 6, 7, 8 -> {
                require(interaction && expectedRevision > 0 && controllerId != "00".repeat(16) &&
                    subjectId != "00".repeat(16)) { "invalid queue request" }
                when (action) {
                    5 -> require(this.payload.size == 17)
                    6 -> require(this.payload.size == 19 && ByteBuffer.wrap(this.payload, 17, 2).short.toInt() > 0)
                    7 -> {
                        require(this.payload.size in 18..4112)
                        val text = try {
                            Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                                .onUnmappableCharacter(CodingErrorAction.REPORT)
                                .decode(ByteBuffer.wrap(this.payload, 17, this.payload.size - 17)).toString()
                        } catch (_: CharacterCodingException) {
                            throw IllegalArgumentException("invalid queue replacement")
                        }
                        require(phoneControlSendPayload(text).contentEquals(
                            byteArrayOf(1) + this.payload.copyOfRange(17, this.payload.size)))
                    }
                    8 -> require(this.payload.size == 1)
                }
                require(this.payload[0].toInt() == 1)
            }
            9 -> require(interaction && expectedRevision > 0 && controllerId != "00".repeat(16) &&
                subjectId != "00".repeat(16) && this.payload.size == 17 && this.payload[0].toInt() == 1 &&
                this.payload.drop(1).any { it != 0.toByte() }) { "invalid Stop request" }
            10, 11 -> {
                require(interaction == (action == 10) && expectedRevision > 0 && controllerId != "00".repeat(16) &&
                    subjectId != "00".repeat(16) && this.payload.size in 18..4096 && this.payload[0].toInt() == 1 &&
                    this.payload.copyOfRange(1, 17).any { it != 0.toByte() }) { "invalid replacement request" }
                val target = phoneControlHex(this.payload.copyOfRange(1, 17))
                if (action == 10) {
                    val text = try {
                        Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                            .onUnmappableCharacter(CodingErrorAction.REPORT)
                            .decode(ByteBuffer.wrap(this.payload, 17, this.payload.size - 17)).toString()
                    } catch (_: CharacterCodingException) {
                        throw IllegalArgumentException("invalid replacement text")
                    }
                    require(phoneControlReplacementPayload(target, text).contentEquals(this.payload))
                } else {
                    require(this.payload.size == 49)
                    require(phoneControlReplacementDispatchPayload(target, phoneControlHex(this.payload.copyOfRange(17, 33)),
                        phoneControlHex(this.payload.copyOfRange(33, 49))).contentEquals(this.payload))
                }
            }
            12, 13 -> {
                require(expectedRevision > 0 && controllerId != "00".repeat(16) && subjectId != "00".repeat(16) &&
                    (action != 13 || interaction)) { "invalid settings request" }
                if (action == 12) require(this.payload.contentEquals(byteArrayOf(1)))
                else {
                    require(this.payload.size == 3 && this.payload[0].toInt() == 1)
                    require(phoneControlSettingPayload(this.payload[1].toInt() and 0xff,
                        this.payload[2].toInt() and 0xff).contentEquals(this.payload))
                }
            }
            48, 49, 50 -> require(this.payload.size == 17 && this.payload.last().toInt() in 1..50 &&
                expectedRevision == 0L && subjectId == "00".repeat(16) &&
                ((action == 48 && controllerId == "00".repeat(16)) ||
                    (action in 49..50 && controllerId != "00".repeat(16)))) { "invalid discovery request" }
            51 -> {
                require(interaction && expectedRevision == 0L && controllerId != "00".repeat(16) &&
                    subjectId != "00".repeat(16) && operationId != "00".repeat(16) && this.payload.size in 18..529 &&
                    this.payload[0].toInt() == 1) { "invalid create request" }
                val name = try {
                    Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                        .onUnmappableCharacter(CodingErrorAction.REPORT)
                        .decode(ByteBuffer.wrap(this.payload, 17, this.payload.size - 17)).toString()
                } catch (_: CharacterCodingException) {
                    throw IllegalArgumentException("invalid Agent name")
                }
                require(phoneControlCreatePayload(phoneControlHex(this.payload.copyOfRange(1, 17)), name)
                    .contentEquals(this.payload)) { "invalid create selection" }
            }
            52 -> require(this.payload.size == 16 && expectedRevision == 0L &&
                controllerId == "00".repeat(16) && subjectId == "00".repeat(16)) { "invalid prepared discovery" }
            53 -> require(this.payload.isEmpty() && expectedRevision > 0 &&
                controllerId == "00".repeat(16) && subjectId != "00".repeat(16)) { "invalid prepared detail" }
            54 -> require(this.payload.size == 17 && this.payload[0].toInt() in 0..1 &&
                (this.payload[0].toInt() == 1 || this.payload.drop(1).all { it == 0.toByte() }) &&
                expectedRevision == 0L && controllerId == "00".repeat(16) && subjectId == "00".repeat(16)) {
                "invalid Run discovery"
            }
            55, 56 -> require(this.payload.isEmpty() && controllerId == "00".repeat(16)) { "invalid Run detail" }
            57 -> {
                require(this.payload.size == 51 && controllerId != "00".repeat(16) && subjectId != "00".repeat(16)) {
                    "invalid Run Session target"
                }
                val decoded = ByteBuffer.wrap(this.payload)
                require(decoded.get().toInt() == 1) { "invalid Run Session version" }
                val run = ByteArray(16).also { decoded.get(it) }
                val owner = ByteArray(16).also { decoded.get(it) }
                val runRevision = decoded.long
                val before = decoded.long
                val limit = decoded.short.toInt() and 0xffff
                require(run.any { it != 0.toByte() } && owner.any { it != 0.toByte() } && runRevision in 1L..MAX_WIRE_INTEGER) {
                    "invalid Run owner"
                }
                phoneControlReadPayload(before, limit)
            }
            80 -> {
                require(expectedRevision == 0L && controllerId == "00".repeat(16) && subjectId != "00".repeat(16)) {
                    "invalid saved review target"
                }
                validateSavedReviewPayload(this.payload)
            }
            81 -> require(this.payload.size == 18 && this.payload[0].toInt() in 0..1 &&
                (this.payload[0].toInt() == 1 || this.payload.slice(1..16).all { it == 0.toByte() }) && this.payload.last().toInt() in 1..50 &&
                expectedRevision == 0L && controllerId == "00".repeat(16) && subjectId == "00".repeat(16)) {
                "invalid voice history"
            }
            82 -> require(this.payload.size == 20 && expectedRevision == 0L &&
                controllerId != "00".repeat(16) && subjectId != "00".repeat(16) &&
                ByteBuffer.wrap(this.payload, 16, 4).int in 0..64 * 1024 * 1024) { "invalid voice result" }
            83 -> {
                require(this.payload.size == 169 && this.payload[0].toInt() == 1 && !interaction &&
                    expectedRevision == 0L && controllerId != "00".repeat(16) && subjectId != "00".repeat(16) &&
                    operationId != "00".repeat(16)) { "invalid voice admission" }
                val metadata = ByteBuffer.wrap(this.payload, 49, 24)
                require(metadata.long in 1..MAX_WIRE_INTEGER && metadata.long in 1..MAX_WIRE_INTEGER &&
                    metadata.long in 1..20L * 1024 * 1024) { "invalid voice metadata" }
            }
            84, 85 -> require(this.payload.size == (if (action == 84) 16 else 32) && expectedRevision == 0L &&
                controllerId != "00".repeat(16) && subjectId != "00".repeat(16) &&
                operationId != "00".repeat(16) && (action != 85 || this.payload.drop(16).any { it != 0.toByte() })) { "invalid voice job mutation" }
            86 -> require(interaction && controllerId == "00".repeat(16) && subjectId == "00".repeat(16) &&
                operationId != "00".repeat(16) &&
                (this.payload.contentEquals(byteArrayOf(2)) || this.payload.size == 17 &&
                    this.payload[0].toInt() == 1 && this.payload.drop(1).any { it != 0.toByte() })) {
                "invalid stopped Attention dismissal"
            }
            87, 88 -> {
                require(interaction && controllerId == "00".repeat(16) && subjectId == "00".repeat(16) &&
                    operationId != "00".repeat(16)) { "invalid recorded Attention request" }
                if (action == 87) require(this.payload.contentEquals(byteArrayOf(1)))
                else {
                    require(this.payload.size >= 2 && this.payload[0].toInt() == 1)
                    val count = this.payload[1].toInt() and 0xff
                    require(count in 1..50 && this.payload.size == 2 + count * 80)
                    val keys = mutableSetOf<String>()
                    for (index in 0 until count) {
                        val offset = 2 + index * 80
                        for (part in 0..2) require(this.payload.copyOfRange(offset + part * 16, offset + (part + 1) * 16)
                            .any { it != 0.toByte() })
                        require(keys.add(phoneControlHex(this.payload.copyOfRange(offset, offset + 32))))
                    }
                }
            }
            else -> throw IllegalArgumentException("unsupported action")
        }
    }

    fun transcript(): ByteArray = ByteArrayOutputStream().apply {
        write(TRANSCRIPT_PREFIX)
        write(byteArrayOf(1, 2))
        field(grantId, 16)
        number(grantRevision)
        field(periodId, 16)
        field(receiverIdentity, 32)
        field(controllerId, 16)
        field(subjectId, 16)
        write(action)
        field(payloadHash, 32)
        field(operationId, 16)
        number(expectedRevision)
        write(if (interaction) 1 else 0)
    }.toByteArray()

    fun json(signature: ByteArray): JSONObject {
        transcript()
        require(signature.size in 8..72) { "invalid signature" }
        return JSONObject().put("grant_id", grantId).put("grant_revision", grantRevision)
            .put("period_id", periodId).put("receiver_identity", receiverIdentity)
            .put("controller_id", controllerId).put("subject_id", subjectId).put("action", action)
            .put("payload", phoneControlHex(payload)).put("payload_hash", payloadHash)
            .put("operation_id", operationId).put("expected_revision", expectedRevision)
            .put("interaction", if (interaction) 1 else 0).put("signature", phoneControlHex(signature))
    }
}

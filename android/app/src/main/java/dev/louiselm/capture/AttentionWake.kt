package dev.louiselm.capture

/** Parse the closed, content-free wake-up protocol before any effects. */
internal fun attentionWakeGeneration(data: Map<String, String>): Long? {
    if (data.keys != setOf("generation")) return null
    val value = data["generation"] ?: return null
    if (!value.matches(Regex("[1-9][0-9]{0,18}"))) return null
    return value.toLongOrNull()
}

internal data class WakeReference(val generation: Long, val reference: String)

/** No partial publication. Unknown, contradictory or excessively large replies fail as a unit. */
internal fun parseWakeReferences(bytes: ByteArray, generation: Long): List<WakeReference>? {
    if (bytes.size > 8192) return null
    return try {
        val fields = readWireObject(bytes)
        fields.wireKeys("v", "generation", "references")
        require(fields.wireNumber("v") == 1L && fields.wireNumber("generation") == generation)
        val rows = fields.wireArray("references").map {
            val row = requireNotNull(it).wireObject()
            row.wireKeys("generation", "reference")
            val event = row.wireNumber("generation")
            val reference = row.wireHex("reference", 16)
            require(event in 1..generation && reference != "00".repeat(16))
            WakeReference(event, reference)
        }
        require(rows.distinct().size == rows.size && rows.zipWithNext().all { (a, b) -> a.generation <= b.generation })
        rows
    } catch (_: java.io.IOException) {
        null
    } catch (_: IllegalArgumentException) {
        null
    } catch (_: IllegalStateException) {
        null
    }
}

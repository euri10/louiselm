package dev.louiselm.capture

import android.content.Context
import android.media.MediaMetadataRetriever
import org.json.JSONObject
import java.io.DataInputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.UUID

internal data class PendingRecording(
    val id: String,
    val file: File,
    val metadata: File,
    val recordedAtMs: Long,
)

internal data class QueueStatus(
    val pending: Int,
    val attention: Int,
    val oldestPendingAgeMs: Long?,
    val lastSyncAtMs: Long?,
    val latestFailure: String?,
)

internal data class CaptureRecord(
    val id: String,
    val recordedAtMs: Long,
    val durationMs: Long,
    val mimeType: String,
    val bytes: Long,
    val sha256: String,
    val audio: File,
)

internal class CaptureStore(context: Context, private val voice: Boolean = false) {
    private val root = File(context.applicationContext.filesDir, if (voice) "voice-captures-v1" else "captures")

    init {
        check(root.mkdirs() || root.isDirectory) { "capture directory could not be created" }
    }

    /** Idempotent removal after the voice metadata journal commits. Never accepts home captures. */
    fun deleteVoice(id: String) {
        require(voice && UUID.fromString(id).toString() == id)
        if (Files.isSymbolicLink(root.toPath())) throw IOException("invalid capture path")
        for (dir in listOf(File(root, id), File(root, ".incoming-$id"))) {
            if (Files.isSymbolicLink(dir.toPath())) throw IOException("invalid recording path")
            if (!dir.exists()) continue
            for (entry in dir.listFiles() ?: throw IOException("recording unavailable")) {
                if (entry.name !in setOf(AUDIO_NAME, MANIFEST_NAME, STATE_NAME)) throw IOException("unknown recording file")
                Files.deleteIfExists(entry.toPath())
            }
            Files.delete(dir.toPath())
        }
        Files.deleteIfExists(File(root, ".recording-$id.m4a").toPath())
        Files.deleteIfExists(File(root, ".recording-$id.json").toPath())
        syncPendingDirectory(root)
    }

    fun begin(): PendingRecording {
        val id = UUID.randomUUID().toString()
        val pending = PendingRecording(
            id,
            File(root, ".recording-$id.m4a"),
            File(root, ".recording-$id.json"),
            System.currentTimeMillis(),
        )
        writeSynced(
            pending.metadata,
            JSONObject().put("id", pending.id).put("recorded_at_ms", pending.recordedAtMs).toString() + "\n",
        )
        return pending
    }

    fun abort(recording: PendingRecording) {
        recording.file.delete()
        recording.metadata.delete()
    }

    fun complete(
        recording: PendingRecording,
        durationMs: Long,
        receiverIdentitySha256: String?,
    ): CaptureRecord {
        require(durationMs > 0) { "recording duration must be positive" }
        require(receiverIdentitySha256 == null || decodeSha256(receiverIdentitySha256) != null) {
            "receiver identity is invalid"
        }
        val incoming = File(root, ".incoming-${recording.id}")
        val destination = File(root, recording.id)
        if (destination.isDirectory) {
            recording.metadata.delete()
            return load(destination)
        }
        check(incoming.mkdir() || incoming.isDirectory) { "incoming capture directory could not be created" }
        val audio = File(incoming, AUDIO_NAME)
        if (!audio.isFile) {
            require(recording.file.isFile && recording.file.length() > 0) { "recorder produced no audio" }
            Files.move(recording.file.toPath(), audio.toPath(), StandardCopyOption.ATOMIC_MOVE)
        }
        val record = CaptureRecord(
            id = recording.id,
            recordedAtMs = recording.recordedAtMs,
            durationMs = durationMs,
            mimeType = MIME_TYPE,
            bytes = audio.length(),
            sha256 = sha256(audio),
            audio = audio,
        )
        val manifestFile = File(incoming, MANIFEST_NAME)
        if (!manifestFile.exists()) writeSynced(manifestFile, manifest(record).toString(2) + "\n")
        val stateFile = File(incoming, STATE_NAME)
        if (!stateFile.exists()) writeSynced(stateFile, initialState(receiverIdentitySha256).toString(2) + "\n")
        check(!destination.exists()) { "capture UUID already exists" }
        Files.move(incoming.toPath(), destination.toPath(), StandardCopyOption.ATOMIC_MOVE)
        recording.metadata.delete()
        return record.copy(audio = File(destination, AUDIO_NAME))
    }

    fun recover(receiverIdentitySha256: String?) {
        require(receiverIdentitySha256 == null || decodeSha256(receiverIdentitySha256) != null) {
            "receiver identity is invalid"
        }
        root.listFiles()
            .orEmpty()
            .filter { it.isFile && it.name.startsWith(".recording-") && it.name.endsWith(".json") }
            .sortedBy { it.name }
            .forEach { metadata -> runCatching { recover(metadata, receiverIdentitySha256) } }
    }

    /**
     * IDs of left-over recordings with audio that [recover] cannot read. A running recording looks the
     * same, so callers must not show or delete anything from a check made while one is active.
     */
    fun damaged(): Set<String> = root.listFiles().orEmpty()
        .filter { it.isFile && it.name.startsWith(".recording-") && it.name.endsWith(".json") }
        .map { it.name.removePrefix(".recording-").removeSuffix(".json") }
        .filter(::isDamaged)
        .toSet()

    /** Delete only left-over recordings that still cannot be read. Published captures are never touched. */
    fun deleteDamaged(ids: Set<String>) = ids.filter(::isDamaged).forEach { id ->
        val incoming = File(root, ".incoming-$id")
        Files.deleteIfExists(File(root, ".recording-$id.m4a").toPath())
        incoming.listFiles().orEmpty().forEach { Files.delete(it.toPath()) }
        Files.deleteIfExists(incoming.toPath())
        // Last, so an interrupted deletion can be repeated.
        Files.deleteIfExists(File(root, ".recording-$id.json").toPath())
    }

    private fun isDamaged(id: String): Boolean {
        if (runCatching { UUID.fromString(id) }.isFailure || File(root, id).exists()) return false
        val audio = leftOverAudio(id)
        if (!audio.isFile || audio.length() == 0L) return false
        return runCatching { mediaDurationMs(audio) }.getOrNull() == null && audio.isFile
    }

    private fun leftOverAudio(id: String): File = File(root, ".recording-$id.m4a").takeIf { it.isFile }
        ?: File(File(root, ".incoming-$id"), AUDIO_NAME)

    /** Only fresh pending records need automatic scheduling after an interrupted save. */
    fun hasPendingUploadFor(receiverIdentitySha256: String): Boolean {
        require(decodeSha256(receiverIdentitySha256) != null) { "receiver identity is invalid" }
        return pendingDirectories().any {
            val state = readState(it)
            queueBelongsToReceiver(owner(state), receiverIdentitySha256) && state.getString("status") == "pending"
        }
    }

    /** Size rejections remain pending for status and migration, but cannot benefit from retry. */
    fun uploadableFor(receiverIdentitySha256: String): List<CaptureRecord> {
        require(decodeSha256(receiverIdentitySha256) != null) { "receiver identity is invalid" }
        return pendingDirectories()
            .asSequence()
            .filter {
                val state = readState(it)
                queueBelongsToReceiver(owner(state), receiverIdentitySha256) && state.getString("status") != TOO_LARGE
            }
            .map(::load)
            .sortedBy { it.id }
            .toList()
    }

    /** Page by recording time without reading or hashing audio outside the requested page. */
    fun voiceTime(id: String): Long? {
        require(voice && UUID.fromString(id).toString() == id)
        val directory = File(root, id)
        val manifest = File(directory, MANIFEST_NAME)
        if (Files.isSymbolicLink(directory.toPath()) || Files.isSymbolicLink(manifest.toPath()) ||
            !manifest.isFile || manifest.length() !in 1..8192) return null
        return try {
            val value = JSONObject(manifest.readText())
            value.getLong("recorded_at_ms").takeIf { it > 0 && value.getString("id") == id }
        } catch (_: IOException) {
            null
        } catch (_: org.json.JSONException) {
            null
        }
    }

    fun find(id: String): CaptureRecord? {
        require(runCatching { UUID.fromString(id).toString() == id }.getOrDefault(false)) { "capture ID is invalid" }
        val directory = File(root, id)
        if (!directory.exists()) return null
        require(directory.isDirectory && !Files.isSymbolicLink(directory.toPath())) { "capture directory is invalid" }
        return load(directory)
    }

    fun recoverOne(id: String): CaptureRecord? {
        find(id)?.let { return it }
        val metadata = File(root, ".recording-$id.json")
        if (Files.isSymbolicLink(metadata.toPath()) || !metadata.isFile) return null
        val size = metadata.length()
        if (size !in 1L..4096L) throw IOException("pending capture metadata is invalid")
        val bytes = DataInputStream(FileInputStream(metadata)).use { input ->
            val data = ByteArray(size.toInt())
            input.readFully(data)
            if (input.read() != -1) throw IOException("pending capture metadata changed")
            data
        }
        val value = JSONObject(String(bytes, Charsets.UTF_8))
        if (value.getString("id") != id) throw IOException("pending capture identity is invalid")
        val audio = File(root, ".recording-$id.m4a")
        val incoming = File(root, ".incoming-$id")
        if (Files.isSymbolicLink(audio.toPath()) || Files.isSymbolicLink(incoming.toPath()) ||
            Files.isSymbolicLink(File(incoming, AUDIO_NAME).toPath())) throw IOException("invalid pending capture path")
        recover(metadata, null, value)
        return find(id)
    }

    fun markUploaded(id: String, receiverIdentitySha256: String): Boolean {
        val directory = captureDirectory(id)
        val state = readState(directory)
        if (!queueBelongsToReceiver(owner(state), receiverIdentitySha256)) return false
        state
            .put("status", "uploaded")
            .put("uploaded_at_ms", System.currentTimeMillis())
            .remove("error")
        state.remove("failed_at_ms")
        writeState(directory, state)
        val temporary = File(directory, ".$UPLOADED_NAME")
        writeSynced(temporary, "uploaded\n")
        Files.move(
            temporary.toPath(),
            File(directory, UPLOADED_NAME).toPath(),
            StandardCopyOption.ATOMIC_MOVE,
            StandardCopyOption.REPLACE_EXISTING,
        )
        return true
    }

    fun markUploadError(
        id: String,
        receiverIdentitySha256: String,
        message: String,
        tooLarge: Boolean = false,
    ): Boolean {
        val directory = captureDirectory(id)
        val state = readState(directory)
        if (!queueBelongsToReceiver(owner(state), receiverIdentitySha256)) return false
        state
            .put("status", if (tooLarge) TOO_LARGE else "operator_action")
            .put("error", message.take(300))
            .put("failed_at_ms", System.currentTimeMillis())
        writeState(directory, state)
        return true
    }

    fun unownedPendingCount(): Int = pendingDirectories().count { owner(readState(it)) == null }

    fun pendingOwnedBy(receiverIdentitySha256: String): Int {
        require(decodeSha256(receiverIdentitySha256) != null) { "receiver identity is invalid" }
        return pendingDirectories().count {
            queueBelongsToReceiver(owner(readState(it)), receiverIdentitySha256)
        }
    }

    fun assignUnowned(receiverIdentitySha256: String): Int =
        reassignPending(null, receiverIdentitySha256)

    fun migratePending(fromIdentitySha256: String, toIdentitySha256: String): Int =
        reassignPending(fromIdentitySha256, toIdentitySha256)

    fun queueStatus(nowMs: Long = System.currentTimeMillis()): QueueStatus {
        require(nowMs > 0) { "current time must be positive" }
        val pending = pendingDirectories()
        var oldestRecordedAtMs: Long? = null
        var latestFailureAtMs: Long? = null
        var latestFailure: String? = null
        var attention = 0
        pending.forEach { directory ->
            val recordedAtMs = JSONObject(File(directory, MANIFEST_NAME).readText()).getLong("recorded_at_ms")
            oldestRecordedAtMs = minOf(oldestRecordedAtMs ?: recordedAtMs, recordedAtMs)
            val state = readState(directory)
            val status = state.getString("status")
            if (status == "operator_action" || status == TOO_LARGE) {
                attention += 1
                val failedAtMs = state.optLong("failed_at_ms", 0)
                if (failedAtMs > (latestFailureAtMs ?: 0)) {
                    latestFailureAtMs = failedAtMs
                    latestFailure = state.optString("error").takeIf(String::isNotBlank)
                }
            }
        }
        val lastSyncAtMs = captureDirectories()
            .map { readState(it).optLong("uploaded_at_ms", 0) }
            .filter { it > 0 }
            .maxOrNull()
        return QueueStatus(
            pending = pending.size,
            attention = attention,
            oldestPendingAgeMs = oldestRecordedAtMs?.let { (nowMs - it).coerceAtLeast(0) },
            lastSyncAtMs = lastSyncAtMs,
            latestFailure = latestFailure,
        )
    }

    private fun recover(metadata: File, receiverIdentitySha256: String?, value: JSONObject = JSONObject(metadata.readText())) {
        val id = value.getString("id")
        require(runCatching { UUID.fromString(id) }.isSuccess) { "pending capture ID is invalid" }
        val recordedAtMs = value.getLong("recorded_at_ms")
        require(recordedAtMs > 0) { "pending capture time is invalid" }
        val destination = File(root, id)
        if (destination.isDirectory) {
            metadata.delete()
            return
        }
        val recording = File(root, ".recording-$id.m4a")
        val audio = leftOverAudio(id)
        if (!audio.isFile || audio.length() == 0L) return
        val durationMs = mediaDurationMs(audio) ?: return
        complete(PendingRecording(id, recording, metadata, recordedAtMs), durationMs, receiverIdentitySha256)
    }

    private fun load(directory: File): CaptureRecord {
        val value = JSONObject(File(directory, MANIFEST_NAME).readText())
        val id = value.getString("id")
        require(id == directory.name && runCatching { UUID.fromString(id) }.isSuccess) { "capture ID is invalid" }
        val audio = File(directory, AUDIO_NAME)
        require(audio.isFile) { "capture audio is missing" }
        val record = CaptureRecord(
            id = id,
            recordedAtMs = value.getLong("recorded_at_ms"),
            durationMs = value.getLong("duration_ms"),
            mimeType = value.getString("mime_type"),
            bytes = value.getLong("bytes"),
            sha256 = value.getString("sha256"),
            audio = audio,
        )
        require(record.recordedAtMs > 0 && record.durationMs > 0) { "capture metadata is invalid" }
        require(record.mimeType == MIME_TYPE && record.bytes == audio.length()) { "capture audio metadata changed" }
        val recordedDigest = decodeSha256(record.sha256) ?: throw IllegalArgumentException("capture digest is invalid")
        val actualDigest = decodeSha256(sha256(audio)) ?: throw IllegalStateException("computed digest is invalid")
        require(MessageDigest.isEqual(recordedDigest, actualDigest)) {
            "capture audio digest changed"
        }
        return record
    }

    private fun reassignPending(fromIdentitySha256: String?, toIdentitySha256: String): Int {
        require(fromIdentitySha256 == null || decodeSha256(fromIdentitySha256) != null) {
            "current receiver identity is invalid"
        }
        require(decodeSha256(toIdentitySha256) != null) { "new receiver identity is invalid" }
        var changed = 0
        pendingDirectories().forEach { directory ->
            val state = readState(directory)
            if (owner(state) == fromIdentitySha256) {
                state
                    .put("receiver_identity_sha256", toIdentitySha256)
                    .put("status", "pending")
                    .remove("error")
                state.remove("failed_at_ms")
                writeState(directory, state)
                changed += 1
            }
        }
        return changed
    }

    private fun captureDirectories(): List<File> = root.listFiles()
        .orEmpty()
        .filter { it.isDirectory && !it.name.startsWith('.') }

    private fun pendingDirectories(): List<File> = captureDirectories()
        .filter { !File(it, UPLOADED_NAME).exists() }

    private fun readState(directory: File): JSONObject {
        val file = File(directory, STATE_NAME)
        if (!file.isFile) return initialState(null)
        val state = JSONObject(file.readText())
        require(state.getInt("schema_version") == STATE_SCHEMA_VERSION) { "upload state version is unsupported" }
        val identity = owner(state)
        require(identity == null || decodeSha256(identity) != null) { "upload owner identity is invalid" }
        return state
    }

    private fun owner(state: JSONObject): String? =
        if (state.isNull("receiver_identity_sha256")) null else state.getString("receiver_identity_sha256")

    private fun writeState(directory: File, value: JSONObject) {
        val target = File(directory, STATE_NAME)
        val temporary = File(directory, ".$STATE_NAME")
        writeSynced(temporary, value.toString(2) + "\n")
        Files.move(
            temporary.toPath(),
            target.toPath(),
            StandardCopyOption.ATOMIC_MOVE,
            StandardCopyOption.REPLACE_EXISTING,
        )
    }

    private fun captureDirectory(id: String): File {
        require(runCatching { UUID.fromString(id) }.isSuccess) { "capture ID is invalid" }
        return File(root, id).also { require(it.isDirectory) { "capture does not exist" } }
    }

    private fun manifest(record: CaptureRecord) = JSONObject()
        .put("schema_version", 1)
        .put("id", record.id)
        .put("source", "android")
        .put("recorded_at_ms", record.recordedAtMs)
        .put("duration_ms", record.durationMs)
        .put("mime_type", record.mimeType)
        .put("bytes", record.bytes)
        .put("sha256", record.sha256)

    private fun initialState(receiverIdentitySha256: String?) = JSONObject()
        .put("schema_version", STATE_SCHEMA_VERSION)
        .put("status", "pending")
        .put("receiver_identity_sha256", receiverIdentitySha256 ?: JSONObject.NULL)

    companion object {
        private const val MIME_TYPE = "audio/mp4"
        private const val AUDIO_NAME = "audio.m4a"
        private const val MANIFEST_NAME = "capture.json"
        private const val STATE_NAME = "upload.json"
        private const val UPLOADED_NAME = "uploaded"
        private const val TOO_LARGE = "too_large"
        private const val STATE_SCHEMA_VERSION = 1

        private fun writeSynced(file: File, value: String) {
            FileOutputStream(file).use { output ->
                output.write(value.toByteArray(Charsets.UTF_8))
                output.fd.sync()
            }
        }

        private fun sha256(file: File): String {
            val digest = MessageDigest.getInstance("SHA-256")
            FileInputStream(file).use { input ->
                val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    digest.update(buffer, 0, read)
                }
            }
            return digest.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) }
        }

        private fun mediaDurationMs(file: File): Long? {
            val retriever = MediaMetadataRetriever()
            return try {
                retriever.setDataSource(file.absolutePath)
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()?.takeIf { it > 0 }
            } finally {
                retriever.release()
            }
        }
    }
}

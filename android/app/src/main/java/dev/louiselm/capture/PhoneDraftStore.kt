package dev.louiselm.capture

import java.io.File
import java.io.DataInputStream
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.nio.channels.OverlappingFileLockException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.StandardCopyOption
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

private fun PhoneControlReply.SessionPage.isDraftContext() =
    exchangeUser == null && entries.size == 1 && entries.single() !is PhoneControlEntry.Thinking

internal data class PhoneDraftSelection(val source: PhoneOfflineSource, val page: PhoneControlReply.SessionPage)
internal enum class PhoneDraftInput(val action: Int, val textLimit: Int) { QUEUE(7, 4095), PLAN(4, 500), QUESTION(4, 4000) }

/** The queue entry or history sequence within one exact Session, not a reusable ACP request ID. */
internal data class PhoneDraftEditor(val kind: PhoneDraftInput, val targetId: String) {
    init {
        if (kind == PhoneDraftInput.QUEUE) {
            phoneControlHex(targetId, 16)
            require(targetId != "00".repeat(16))
        } else {
            val sequence = targetId.toLongOrNull()
            require(sequence != null && sequence in 1..9_007_199_254_740_991L && sequence.toString() == targetId)
        }
    }
}

internal data class PhoneDraft(
    val source: PhoneOfflineSource, val text: String, val context: List<PhoneDraftSelection>,
    val editor: PhoneDraftEditor? = null,
    val submitted: PhoneDraftSubmission? = null,
)
/** Binds each included note or feedback to the full reviewed answer, including omitted selections. */
internal data class PhoneDraftAnswerBinding(val expectedRevision: Long, val payloadHash: String) {
    init {
        require(expectedRevision in 1..9_007_199_254_740_991L)
        phoneControlHex(payloadHash, 32)
    }
}

/** The original editor's ciphertext revision and the exact reviewed wire text. */
internal data class PhoneDraftSubmission(val revision: String, val text: String, val queueRevision: Long? = null,
    val answer: PhoneDraftAnswerBinding? = null)
internal data class PhoneDraftListing(
    val drafts: List<PhoneDraft>, val damaged: List<String>, val revisions: Map<String, String> = emptyMap(),
    val submissions: Map<PhoneSubmittedDraft, PhoneDraft> = emptyMap(),
    val modified: Map<String, Long> = emptyMap(),
    val blockedSends: Set<String> = emptySet(),
)
internal enum class PhoneDraftSave { SAVED, BYTE_LIMIT, COUNT_LIMIT, DAMAGED, CANCELLED, INVALID, CONFLICT }
internal enum class PhoneDraftSettlement { CONSUMED, SUBMISSION_CONSUMED, MISSING, DIFFERENT, CANCELLED }

/** No draft text or decrypting key crosses the screen-lock write boundary. */
internal data class PhoneSealedDraft(val id: String, val keyId: String, val ciphertext: ByteArray, val epoch: Long = 0)

/** Match retained text to its exact payload-free action identity without consulting a live target. */
internal fun PhoneDraft.matchesTextSubmission(reference: PhoneSubmittedDraft, action: PendingPhoneAction): Boolean {
    val target = editor ?: return false
    val reviewed = submitted ?: return false
    if (action.action != target.kind.action || reference !in action.textDrafts ||
        reference.revision != reviewed.revision || action.receiverIdentity != source.receiver ||
        action.controllerId != source.target.controllerId || action.subjectId != source.target.subjectId) return false
    return when (target.kind) {
        PhoneDraftInput.QUEUE -> action.expectedRevision == reviewed.queueRevision &&
            action.payloadHash == phoneControlHex(MessageDigest.getInstance("SHA-256")
                .digest(phoneControlQueuePayload(7, target.targetId, text = reviewed.text)))
        PhoneDraftInput.PLAN, PhoneDraftInput.QUESTION -> reviewed.answer?.let {
            action.expectedRevision == it.expectedRevision && action.payloadHash == it.payloadHash
        } == true
    }
}

/** Separate encrypted phone work. Call filesystem operations on a background thread. */
internal class PhoneDraftStore(private val root: File) {
    // Only accessed inside locked(). A lock-time write may replace bytes we have already
    // authenticated, never an unreadable or externally changed record.
    private val batch = SavedBatch(root) { name ->
        require(name.matches(Regex("[0-9a-f]{64}[.]draft")))
        File(root, name)
    }
    private val deletionEpochs = java.util.concurrent.ConcurrentHashMap<String, Long>()
    private fun epoch(id: String) = deletionEpochs[id] ?: 0L
    private var undoKey: String? = null

    /** Delete only the reviewed editors. Submitted revisions have independent identities. */
    fun deleteSaved(drafts: List<PhoneDraft>, key: SecretKey, pending: Set<PhoneSubmittedDraft> = emptySet(),
        permitted: () -> Boolean): Boolean = locked {
        if (!keyMatches(key, false)) return@locked false
        val names = drafts.map { draft ->
            if (draft.submitted != null) return@locked false
            val id = recordId(draft)
            val file = File(root, "$id.draft")
            if (!file.exists() || read(file, key) != draft) return@locked false
            // read authenticated this exact ciphertext under the store lock.
            val revision = authenticatedRevisions[id]?.second ?: return@locked false
            if (PhoneSubmittedDraft(id, revision) in pending) return@locked false
            file.name
        }
        if (!batch.delete(names, permitted)) return@locked false
        undoKey = keyId(key)
        for (name in names) {
            val id = name.removeSuffix(".draft")
            deletionEpochs[id] = epoch(id) + 1
            authenticatedRevisions.remove(id)
        }
        true
    }

    fun undoSaved(key: SecretKey, permitted: () -> Boolean): Boolean = locked {
        if (undoKey != keyId(key) || !keyMatches(key, false)) return@locked false
        val live = records()
        if (live.size + batch.sizes.size > MAX_DRAFTS ||
            live.sumOf { it.length() } + batch.sizes.sum() > MAX_TOTAL_BYTES) return@locked false
        batch.undo(permitted)
    }

    fun forgetDeleted() = locked { batch.forget() }

    private val authenticatedRevisions = mutableMapOf<String, Pair<String, String>>()

    fun id(source: PhoneOfflineSource, editor: PhoneDraftEditor? = null): String {
        validateSource(source)
        val identity = "draft:${source.receiver}:${source.target.controllerId}:${source.target.subjectId}" +
            (editor?.let { ":${it.kind.name}:${it.targetId}" } ?: "")
        return phoneControlHex(MessageDigest.getInstance("SHA-256").digest(identity.toByteArray(Charsets.UTF_8)))
    }

    fun submittedReference(draft: PhoneDraft): PhoneSubmittedDraft? =
        draft.submitted?.let { PhoneSubmittedDraft(id(draft.source, draft.editor), it.revision) }

    private fun submissionId(reference: PhoneSubmittedDraft): String {
        phoneControlHex(reference.id, 32)
        phoneControlHex(reference.revision, 32)
        return phoneControlHex(MessageDigest.getInstance("SHA-256")
            .digest("submitted:${reference.id}:${reference.revision}".toByteArray(Charsets.US_ASCII)))
    }

    fun recordId(draft: PhoneDraft): String =
        submittedReference(draft)?.let(::submissionId) ?: id(draft.source, draft.editor)

    /**
     * Retain the exact reviewed version before transmission, under the local draft key.
     * The existing action reference stays payload-free and identifies both this copy
     * and the original editor revision. Never replace an existing submitted version.
     */
    fun retainSubmission(draft: PhoneDraft, text: String, key: SecretKey, expected: PhoneSubmittedDraft? = null,
        queueRevision: Long? = null, answer: PhoneDraftAnswerBinding? = null, mayCommit: () -> Boolean): PhoneDraft? = locked {
        require(draft.submitted == null)
        validateSubmission(draft, text, queueRevision, answer)
        val id = id(draft.source, draft.editor)
        require(draft.editor == null || expected?.id == id)
        if (!mayCommit() || !keyMatches(key, false)) return@locked null
        if (draft.editor == null && !Files.notExists(File(root, "$id.send-block").toPath(), LinkOption.NOFOLLOW_LINKS)) return@locked null
        val editor = File(root, "$id.draft")
        if (!editor.exists() || read(editor, key) != draft) return@locked null
        val revision = ciphertextRevision(readCiphertext(editor))
        if (expected != null && expected != PhoneSubmittedDraft(id, revision)) return@locked null
        val retained = draft.copy(submitted = PhoneDraftSubmission(revision, text, queueRevision, answer))
        val identifier = recordId(retained)
        val files = records()
        if (Files.exists(File(root, "$identifier.draft").toPath(), LinkOption.NOFOLLOW_LINKS)) return@locked null
        val encoded = encodeWithinLimit(retained) ?: return@locked null
        val write = PhoneSealedDraft(identifier, keyId(key), encrypt(encoded, identifier, key))
        if (publish(write, files, null, mayCommit) != PhoneDraftSave.SAVED) return@locked null
        // A crash after publication but before separating the editor cannot lose
        // the submitted version. list() finishes that interrupted local transfer.
        syncPendingDirectory(root)
        retained
    }

    /** Complete the local move after an attempted action, never deleting newer editor bytes. */
    fun separateSubmission(reference: PhoneSubmittedDraft, key: SecretKey, mayCommit: () -> Boolean): Boolean = locked {
        if (readSubmission(reference, key) == null || !mayCommit()) return@locked false
        removeEditorCopy(reference)
        true
    }

    /**
     * A known unsent refusal with no retained action leaves the original draft. If a
     * reload already separated it, restore it before removing the prepared copy.
     * A different, newer editor is never overwritten.
     */
    fun abandonSubmission(reference: PhoneSubmittedDraft, key: SecretKey, mayCommit: () -> Boolean): Boolean = locked {
        val retained = readSubmission(reference, key) ?: return@locked false
        val draft = retained.copy(submitted = null)
        val editor = File(root, "${reference.id}.draft")
        if (!mayCommit()) return@locked false
        if (Files.exists(editor.toPath(), LinkOption.NOFOLLOW_LINKS)) {
            if (read(editor, key) != draft) return@locked false
        } else {
            val encoded = encodeWithinLimit(draft) ?: return@locked false
            val write = PhoneSealedDraft(reference.id, keyId(key), encrypt(encoded, reference.id, key))
            if (publish(write, records(), null, mayCommit) != PhoneDraftSave.SAVED) return@locked false
            syncPendingDirectory(root)
        }
        if (!mayCommit()) return@locked false
        removeRecord(submissionId(reference))
        true
    }

    /** Explicit disposal of the local submitted copy, not of its action evidence. */
    fun discardSubmission(reference: PhoneSubmittedDraft, key: SecretKey, keepSendBlock: Boolean = false,
        mayCommit: () -> Boolean): Boolean = locked {
        val retained = readSubmission(reference, key) ?: return@locked false
        if (!mayCommit()) return@locked false
        if (keepSendBlock) {
            // A crash between publishing the copy and reserving the action is indistinguishable
            // from lost evidence. Persist just the receiver/controller/subject digest first.
            if (retained.editor != null) return@locked false
            val marker = File(root, "${reference.id}.send-block")
            if (!marker.createNewFile() && !Files.isRegularFile(marker.toPath(), LinkOption.NOFOLLOW_LINKS)) return@locked false
            syncPendingDirectory(root)
            if (!mayCommit()) return@locked false
        }
        removeEditorCopy(reference)
        removeRecord(submissionId(reference))
        true
    }

    /** Retirement must not depend on whether the card's UI callback has arrived. */
    fun hasSubmission(reference: PhoneSubmittedDraft, key: SecretKey): Boolean = locked {
        readSubmission(reference, key) != null
    }

    private fun readSubmission(reference: PhoneSubmittedDraft, key: SecretKey): PhoneDraft? {
        val file = File(root, "${submissionId(reference)}.draft")
        if (!Files.exists(file.toPath(), LinkOption.NOFOLLOW_LINKS)) return null
        if (!keyMatches(key, false)) throw IOException("draft key changed")
        return read(file, key).also {
            if (submittedReference(it) != reference) throw IOException("submitted draft changed")
        }
    }

    private fun removeEditorCopy(reference: PhoneSubmittedDraft) {
        val file = File(root, "${reference.id}.draft")
        if (!Files.exists(file.toPath(), LinkOption.NOFOLLOW_LINKS)) {
            if (authenticatedRevisions[reference.id]?.second == reference.revision) authenticatedRevisions.remove(reference.id)
        } else if (ciphertextRevision(readCiphertext(file)) == reference.revision) {
            removeRecord(reference.id)
        }
    }

    private fun removeRecord(identifier: String) {
        if (!File(root, "$identifier.draft").delete()) throw IOException("draft could not be removed")
        authenticatedRevisions.remove(identifier)
        syncPendingDirectory(root)
    }

    /** The authenticated ciphertext identifies this exact saved version, including after recreation. */
    fun revision(draft: PhoneDraft, key: SecretKey): String? = locked {
        val file = File(root, "${id(draft.source, draft.editor)}.draft")
        if (!file.exists()) return@locked null
        if (!keyMatches(key, false)) throw IOException("draft key changed")
        if (read(file, key) != draft) return@locked null
        phoneControlHex(MessageDigest.getInstance("SHA-256").digest(readCiphertext(file)))
    }

    /** Publish a complete replacement atomically; refusal leaves the previous ciphertext untouched. */
    fun save(draft: PhoneDraft, key: SecretKey, onlyIfAbsentOrSame: Boolean = false, mayCommit: () -> Boolean): PhoneDraftSave =
        save(draft, key, onlyIfAbsentOrSame, null, mayCommit)

    /** Fill only the exact empty draft recorded with a voice job, retaining its selected context. */
    fun fillVoiceTranscript(source: PhoneOfflineSource, revision: String, text: String, key: SecretKey, mayCommit: () -> Boolean): PhoneDraftSave {
        if (!revision.matches(Regex("[0-9a-f]{64}"))) return PhoneDraftSave.INVALID
        var refusal = PhoneDraftSave.CONFLICT
        val original = locked {
            if (!mayCommit()) {
                refusal = PhoneDraftSave.CANCELLED
                return@locked null
            }
            val file = File(root, "${id(source)}.draft")
            if (!file.exists()) return@locked null
            if (!keyMatches(key, false)) {
                refusal = PhoneDraftSave.DAMAGED
                return@locked null
            }
            val draft = try { read(file, key) } catch (_: IOException) { refusal = PhoneDraftSave.DAMAGED; return@locked null }
            catch (_: GeneralSecurityException) { refusal = PhoneDraftSave.DAMAGED; return@locked null }
            catch (_: IllegalArgumentException) { refusal = PhoneDraftSave.DAMAGED; return@locked null }
            catch (_: JSONException) { refusal = PhoneDraftSave.DAMAGED; return@locked null }
            val currentRevision = phoneControlHex(MessageDigest.getInstance("SHA-256").digest(readCiphertext(file)))
            if (draft.source != source || draft.text.isNotEmpty() || currentRevision != revision) return@locked null
            draft
        } ?: return refusal
        return save(original.copy(text = text), key, false, revision, mayCommit)
    }

    /** Apply an explicit choice only to the exact draft the operator reviewed. */
    fun editVoiceTranscript(source: PhoneOfflineSource, previous: PhoneDraft?, text: String,
        key: SecretKey, mayCommit: () -> Boolean): PhoneDraftSave {
        if (previous == null) return save(PhoneDraft(source, text, emptyList()), key, onlyIfAbsentOrSame = true, mayCommit = mayCommit)
        if (previous.source != source || previous.editor != null) return PhoneDraftSave.CONFLICT
        val revision = revision(previous, key) ?: return PhoneDraftSave.CONFLICT
        return save(previous.copy(text = text), key, false, revision, mayCommit)
    }

    private fun save(draft: PhoneDraft, key: SecretKey, onlyIfAbsentOrSame: Boolean, expectedRevision: String?, mayCommit: () -> Boolean): PhoneDraftSave {
        val id = id(draft.source, draft.editor)
        if (draft.submitted != null) return PhoneDraftSave.INVALID
        if (draft.editor != null && draft.context.isNotEmpty()) return PhoneDraftSave.INVALID
        if (!validText(draft.text)) return PhoneDraftSave.INVALID
        val encoded = encodeWithinLimit(draft) ?: return PhoneDraftSave.BYTE_LIMIT
        val generation = epoch(id)
        val encrypted = encrypt(encoded, id, key)
        return locked {
            if (generation != epoch(id)) return@locked PhoneDraftSave.CONFLICT
            if (!mayCommit()) return@locked PhoneDraftSave.CANCELLED
            val files = records()
            if (!keyMatches(key, files.isEmpty())) return@locked PhoneDraftSave.DAMAGED
            val destination = File(root, "$id.draft")
            val existing = files.firstOrNull { it.name == destination.name }
            if (existing != null) {
                val old = try { read(existing, key) } catch (_: IOException) { return@locked PhoneDraftSave.DAMAGED }
                catch (_: GeneralSecurityException) { return@locked PhoneDraftSave.DAMAGED }
                catch (_: IllegalArgumentException) { return@locked PhoneDraftSave.DAMAGED }
                catch (_: JSONException) { return@locked PhoneDraftSave.DAMAGED }
                if (expectedRevision != null && phoneControlHex(MessageDigest.getInstance("SHA-256").digest(readCiphertext(existing))) != expectedRevision) {
                    return@locked PhoneDraftSave.CONFLICT
                }
                if (onlyIfAbsentOrSame) return@locked if (old == draft) PhoneDraftSave.SAVED else PhoneDraftSave.CONFLICT
            } else if (expectedRevision != null) return@locked PhoneDraftSave.CONFLICT
            publish(PhoneSealedDraft(id, keyId(key), encrypted), files, existing, mayCommit)
        }
    }

    /** Seal an already-authored draft snapshot without touching disk. */
    fun sealDraft(draft: PhoneDraft, key: SecretKey): PhoneSealedDraft? {
        if (draft.submitted != null) return null
        if (draft.editor != null && draft.context.isNotEmpty()) return null
        if (!validText(draft.text)) return null
        val id = id(draft.source, draft.editor)
        val generation = epoch(id)
        val encoded = encodeWithinLimit(draft) ?: return null
        return try {
            PhoneSealedDraft(id, keyId(key), encrypt(encoded, id, key), generation)
        } finally {
            encoded.fill(0)
        }
    }

    /** Finish a sealed screen-lock save on the executor, without reopening a local key. */
    fun saveSealed(draft: PhoneSealedDraft): PhoneDraftSave = locked {
        if (draft.epoch != epoch(draft.id)) return@locked PhoneDraftSave.CONFLICT
        phoneControlHex(draft.id, 32)
        phoneControlHex(draft.keyId, 32)
        if (draft.ciphertext.size !in OVERHEAD..MAX_DRAFT_BYTES) return@locked PhoneDraftSave.INVALID
        val files = records()
        if (!keyMatches(draft.keyId, files.isEmpty())) return@locked PhoneDraftSave.DAMAGED
        val existing = files.firstOrNull { it.name == "${draft.id}.draft" }
        val known = authenticatedRevisions[draft.id]
        if (existing == null) {
            if (known != null) return@locked PhoneDraftSave.CONFLICT
        } else if (known != (draft.keyId to ciphertextRevision(readCiphertext(existing)))) {
            return@locked PhoneDraftSave.DAMAGED
        }
        publish(draft, files, existing) { true }
    }

    private fun publish(draft: PhoneSealedDraft, files: List<File>, existing: File?, mayCommit: () -> Boolean): PhoneDraftSave {
        if (existing == null && files.size >= MAX_DRAFTS) return PhoneDraftSave.COUNT_LIMIT
        val used = files.sumOf { it.length() }
        if (used - (existing?.length() ?: 0L) + draft.ciphertext.size > MAX_TOTAL_BYTES) return PhoneDraftSave.BYTE_LIMIT
        val temporary = File.createTempFile(".draft-", ".tmp", root)
        try {
            FileOutputStream(temporary).use { it.write(draft.ciphertext); it.fd.sync() }
            if (!mayCommit()) return PhoneDraftSave.CANCELLED
            Files.move(temporary.toPath(), File(root, "${draft.id}.draft").toPath(),
                StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            authenticatedRevisions[draft.id] = draft.keyId to ciphertextRevision(draft.ciphertext)
            return PhoneDraftSave.SAVED
        } finally {
            // Temporary files contain only authenticated ciphertext.
            if (temporary.exists()) temporary.delete()
        }
    }

    fun list(key: SecretKey): PhoneDraftListing = locked {
        authenticatedRevisions.clear()
        val drafts = mutableListOf<PhoneDraft>()
        val submissions = linkedMapOf<PhoneSubmittedDraft, PhoneDraft>()
        val damaged = mutableListOf<String>()
        val entries = root.listFiles() ?: throw IOException("draft directory unavailable")
        val files = entries.filter { it.name.endsWith(".draft") }
        val blocked = entries.filter { it.name.endsWith(".send-block") }.mapTo(mutableSetOf()) { it.name.removeSuffix(".send-block") }
        if (files.isNotEmpty() && !keyMatches(key, false))
            return@locked PhoneDraftListing(emptyList(), files.map { it.name }, blockedSends = blocked)
        for (file in files) {
            try {
                val draft = read(file, key)
                val reference = submittedReference(draft)
                if (reference == null) drafts.add(draft) else submissions[reference] = draft
            }
            catch (_: IOException) { damaged.add(file.name) }
            catch (_: GeneralSecurityException) { damaged.add(file.name) }
            catch (_: IllegalArgumentException) { damaged.add(file.name) }
            catch (_: JSONException) { damaged.add(file.name) }
        }
        for (reference in submissions.keys) {
            // The durable submitted copy precedes any possible transmission.
            // A killed process may not have deleted the old editor yet.
            val original = drafts.firstOrNull {
                id(it.source, it.editor) == reference.id &&
                    authenticatedRevisions[reference.id]?.second == reference.revision
            } ?: continue
            drafts.remove(original)
            try {
                removeEditorCopy(reference)
            } catch (_: IOException) {
                // The copy is already durable. Do not expose the matching
                // editor or lose the card merely because local cleanup failed.
                damaged.add("${reference.id}.draft")
            }
        }
        PhoneDraftListing(drafts, damaged, authenticatedRevisions.mapValues { it.value.second }, submissions,
            (drafts + submissions.values).associate { recordId(it) to File(root, "${recordId(it)}.draft").lastModified() }, blocked)
    }

    /** Only explicit discard removes a readable draft; pending actions and recordings live elsewhere. */
    fun discard(source: PhoneOfflineSource, key: SecretKey, editor: PhoneDraftEditor? = null, mayCommit: () -> Boolean): Boolean =
        discard(id(source, editor), key, mayCommit)

    /** The UI may discard the opaque ID it already resolved without retaining decrypted source text. */
    fun discard(id: String, key: SecretKey, mayCommit: () -> Boolean): Boolean = locked {
        phoneControlHex(id, 32)
        val file = File(root, "$id.draft")
        // An edit may still be queued for its first save. Fence that write even
        // when there is no file yet. An indeterminate existence check fails closed.
        val absent = Files.notExists(file.toPath(), LinkOption.NOFOLLOW_LINKS)
        if (!absent) {
            if (!keyMatches(key, false)) throw IOException("draft key changed")
            read(file, key)
        }
        if (!mayCommit()) return@locked false
        if (!absent) removeRecord(id)
        deletionEpochs[id] = epoch(id) + 1
        true
    }

    /** Consume only the confirmed version of the expected draft kind/source, or prove it absent or changed. */
    fun settle(submitted: PhoneSubmittedDraft, key: SecretKey, textAction: PendingPhoneAction? = null,
        mayCommit: () -> Boolean): PhoneDraftSettlement = locked {
        phoneControlHex(submitted.id, 32)
        phoneControlHex(submitted.revision, 32)
        if (textAction != null && submitted !in textAction.textDrafts) throw IOException("draft is not part of the action")
        val retained = readSubmission(submitted, key)
        if (retained != null) {
            val matches = if (textAction == null) retained.editor == null else retained.matchesTextSubmission(submitted, textAction)
            if (!matches) throw IOException("submitted draft settlement target changed")
            if (!mayCommit()) return@locked PhoneDraftSettlement.CANCELLED
            removeEditorCopy(submitted)
            removeRecord(submissionId(submitted))
            return@locked PhoneDraftSettlement.SUBMISSION_CONSUMED
        }
        val file = File(root, "${submitted.id}.draft")
        if (!file.exists()) {
            if (Files.exists(file.toPath(), LinkOption.NOFOLLOW_LINKS)) throw IOException("invalid draft path")
            if (!mayCommit()) return@locked PhoneDraftSettlement.CANCELLED
            if (!keyMatches(key, false)) throw IOException("draft key changed")
            syncPendingDirectory(root)
            return@locked PhoneDraftSettlement.MISSING
        }
        if (!keyMatches(key, false)) throw IOException("draft key changed")
        val draft = read(file, key)
        val matches = if (textAction == null) draft.editor == null else
            draft.source.receiver == textAction.receiverIdentity && draft.source.target.controllerId == textAction.controllerId &&
                draft.source.target.subjectId == textAction.subjectId && when (textAction.action) {
                    4 -> draft.editor?.kind in setOf(PhoneDraftInput.PLAN, PhoneDraftInput.QUESTION)
                    7 -> draft.editor?.kind == PhoneDraftInput.QUEUE
                    else -> false
                }
        if (!matches) throw IOException("draft settlement target changed")
        val revision = phoneControlHex(MessageDigest.getInstance("SHA-256").digest(readCiphertext(file)))
        if (revision != submitted.revision) {
            if (!mayCommit()) return@locked PhoneDraftSettlement.CANCELLED
            syncPendingDirectory(root)
            return@locked PhoneDraftSettlement.DIFFERENT
        }
        if (!mayCommit()) return@locked PhoneDraftSettlement.CANCELLED
        if (!file.delete()) throw IOException("draft could not be consumed")
        authenticatedRevisions.remove(submitted.id)
        // The pending identity may be retired only after this deletion survives a crash.
        syncPendingDirectory(root)
        PhoneDraftSettlement.CONSUMED
    }

    /** A newly created wrapped key may replace a loss fence only after all old records are gone. */
    fun installKey(key: SecretKey) = locked {
        if (records().isNotEmpty()) throw IOException("drafts still exist")
        writeKeyMarker(keyId(key))
        syncPendingDirectory(root)
    }

    /** Caller has proved key loss and obtained explicit confirmation. Fence old data keys before deletion. */
    fun resetLost() = locked {
        authenticatedRevisions.clear()
        batch.purge()
        writeKeyMarker("retired")
        for (file in records()) {
            if (Files.isSymbolicLink(file.toPath()) || !file.isFile || !file.delete()) throw IOException("draft deletion failed")
        }
        syncPendingDirectory(root)
    }

    private fun keyMatches(key: SecretKey, allowInitial: Boolean): Boolean = keyMatches(keyId(key), allowInitial)

    private fun keyMatches(keyId: String, allowInitial: Boolean): Boolean {
        val marker = File(root, ".key-id")
        if (Files.isSymbolicLink(marker.toPath())) throw IOException("invalid draft key marker")
        if (!marker.exists()) {
            if (!allowInitial) return false
            writeKeyMarker(keyId)
        }
        if (marker.length() !in 1..64) throw IOException("invalid draft key marker")
        return marker.readText(Charsets.US_ASCII) == keyId
    }

    private fun keyId(key: SecretKey): String {
        val material = key.encoded ?: throw GeneralSecurityException("draft key unavailable")
        require(material.size == 32)
        return phoneControlHex(MessageDigest.getInstance("SHA-256").digest(material))
    }

    private fun writeKeyMarker(value: String) {
        val temporary = File.createTempFile(".key-id-", ".tmp", root)
        try {
            FileOutputStream(temporary).use { it.write(value.toByteArray(Charsets.US_ASCII)); it.fd.sync() }
            Files.move(temporary.toPath(), File(root, ".key-id").toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } finally {
            // This marker identifies a random key and contains no draft content.
            if (temporary.exists()) temporary.delete()
        }
    }

    private fun read(file: File, key: SecretKey): PhoneDraft {
        val id = file.name.removeSuffix(".draft")
        if (!id.matches(Regex("[0-9a-f]{64}"))) throw IOException("invalid draft record")
        val encrypted = readCiphertext(file)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, encrypted, 0, NONCE_BYTES))
        cipher.updateAAD(id.toByteArray(Charsets.US_ASCII))
        val draft = decode(cipher.doFinal(encrypted, NONCE_BYTES, encrypted.size - NONCE_BYTES))
        if (recordId(draft) != id) throw IOException("draft identity changed")
        authenticatedRevisions[id] = keyId(key) to ciphertextRevision(encrypted)
        return draft
    }

    private fun ciphertextRevision(bytes: ByteArray): String =
        phoneControlHex(MessageDigest.getInstance("SHA-256").digest(bytes))

    private fun readCiphertext(file: File): ByteArray {
        val size = file.length()
        if (Files.isSymbolicLink(file.toPath()) || !file.isFile || size !in OVERHEAD.toLong()..MAX_DRAFT_BYTES.toLong()) {
            throw IOException("invalid draft record")
        }
        return DataInputStream(FileInputStream(file)).use { input ->
            val bytes = ByteArray(size.toInt())
            input.readFully(bytes)
            if (input.read() != -1) throw IOException("draft length changed")
            bytes
        }
    }

    private fun records(): List<File> = (root.listFiles() ?: throw IOException("draft directory unavailable"))
        .filter { it.name.endsWith(".draft") }

    // Serialize local removal with saves, voice fills and reconciliation across Activities.
    // The JVM rejects overlapping file locks even on different threads. Keep tryLock for
    // other processes. No network operation or key unwrap runs inside this section.
    private fun <T> locked(block: () -> T): T = synchronized(PhoneDraftStore::class.java) {
        if (Files.isSymbolicLink(root.toPath())) throw IOException("invalid draft directory")
        if (!root.isDirectory && !root.mkdirs() && !root.isDirectory) throw IOException("draft directory unavailable")
        val lockFile = File(root, ".lock")
        if (Files.isSymbolicLink(lockFile.toPath())) throw IOException("invalid draft lock")
        FileOutputStream(lockFile, true).channel.use { channel ->
            val lock = try { channel.tryLock() } catch (_: OverlappingFileLockException) { null }
                ?: throw IOException("draft store busy")
            lock.use { batch.recover(); block() }
        }
    }

    private fun encrypt(bytes: ByteArray, id: String, key: SecretKey): ByteArray {
        val nonce = ByteArray(NONCE_BYTES).also { SecureRandom().nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, nonce))
        cipher.updateAAD(id.toByteArray(Charsets.US_ASCII))
        return nonce + cipher.doFinal(bytes)
    }

    private fun encodeWithinLimit(draft: PhoneDraft): ByteArray? {
        if (draft.text.toByteArray(Charsets.UTF_8).size > MAX_DRAFT_BYTES || draft.context.size > MAX_SELECTIONS) return null
        return encode(draft)?.takeIf { it.size <= MAX_DRAFT_BYTES - OVERHEAD }
    }

    private fun encode(draft: PhoneDraft): ByteArray? {
        val selections = JSONArray()
        var estimatedBytes = draft.text.toByteArray(Charsets.UTF_8).size
        for (selection in draft.context) {
            validateSource(selection.source)
            require(selection.page.controllerId == selection.source.target.controllerId && selection.page.subjectId == selection.source.target.subjectId)
            require(selection.page.isDraftContext())
            val page = encodePhoneOfflinePage(selection.page)
            estimatedBytes += page.size
            if (estimatedBytes > MAX_DRAFT_BYTES) return null
            selections.put(JSONObject().put("source", sourceJson(selection.source))
                .put("page", String(page, Charsets.UTF_8)))
        }
        return JSONObject().put("v", 1).put("source", sourceJson(draft.source)).put("text", draft.text)
            .put("context", selections).apply {
                draft.editor?.let { put("editor", JSONObject().put("kind", it.kind.name).put("target", it.targetId)) }
                draft.submitted?.let {
                    put("submitted", JSONObject().put("revision", it.revision).put("text", it.text).apply {
                        it.queueRevision?.let { revision -> put("queue_revision", revision) }
                        it.answer?.let { answer ->
                            put("answer_revision", answer.expectedRevision)
                            put("answer_payload_hash", answer.payloadHash)
                        }
                    })
                }
            }.toString().toByteArray(Charsets.UTF_8)
    }

    private fun decode(bytes: ByteArray): PhoneDraft {
        val json = JSONObject(String(bytes, Charsets.UTF_8))
        require(json.getInt("v") == 1)
        val source = parseSource(json.getJSONObject("source"))
        val text = json.getString("text")
        val items = json.getJSONArray("context")
        require(items.length() <= MAX_SELECTIONS)
        val selections = (0 until items.length()).map { index ->
            val item = items.getJSONObject(index)
            val selectedSource = parseSource(item.getJSONObject("source"))
            val page = parsePhoneOfflinePage(item.getString("page").toByteArray(Charsets.UTF_8))
                ?: throw IOException("invalid selected context")
            require(page.controllerId == selectedSource.target.controllerId && page.subjectId == selectedSource.target.subjectId && page.isDraftContext())
            PhoneDraftSelection(selectedSource, page)
        }
        val editor = if (json.has("editor")) {
            val value = json.getJSONObject("editor")
            require(value.keys().asSequence().toSet() == setOf("kind", "target"))
            val kind = value.get("kind") as? String ?: throw IOException("invalid draft editor")
            val target = value.get("target") as? String ?: throw IOException("invalid draft target")
            PhoneDraftEditor(PhoneDraftInput.valueOf(kind), target)
        } else null
        require(editor == null || selections.isEmpty())
        val draft = PhoneDraft(source, text, selections, editor)
        val submitted = if (json.has("submitted")) {
            val value = json.getJSONObject("submitted")
            val fields = setOf("revision", "text") + when (editor?.kind) {
                null -> emptySet()
                PhoneDraftInput.QUEUE -> setOf("queue_revision")
                PhoneDraftInput.PLAN, PhoneDraftInput.QUESTION -> setOf("answer_revision", "answer_payload_hash")
            }
            require(value.keys().asSequence().toSet() == fields)
            val revision = value.get("revision") as? String ?: throw IOException("invalid submitted revision")
            phoneControlHex(revision, 32)
            val sentText = value.get("text") as? String ?: throw IOException("invalid submitted text")
            val queueRevision = if (value.has("queue_revision")) submissionRevision(value, "queue_revision") else null
            val answer = if (value.has("answer_revision")) PhoneDraftAnswerBinding(submissionRevision(value, "answer_revision"),
                value.get("answer_payload_hash") as? String ?: throw IOException("invalid submitted answer hash")) else null
            validateSubmission(draft, sentText, queueRevision, answer)
            PhoneDraftSubmission(revision, sentText, queueRevision, answer)
        } else null
        return draft.copy(submitted = submitted)
    }

    private fun submissionRevision(value: JSONObject, field: String): Long = when (val number = value.get(field)) {
        is Int -> number.toLong()
        is Long -> number
        else -> throw IOException("invalid submitted action revision")
    }

    private fun validateSubmission(draft: PhoneDraft, text: String, queueRevision: Long?, answer: PhoneDraftAnswerBinding?) {
        val editor = draft.editor
        when (editor?.kind) {
            null -> {
                require(queueRevision == null && answer == null)
                phoneControlSendPayload(text)
            }
            PhoneDraftInput.QUEUE -> {
                require(answer == null && draft.context.isEmpty() && draft.text == text &&
                    queueRevision != null && queueRevision in 1..9_007_199_254_740_991L)
                phoneControlQueuePayload(7, editor.targetId, text = text)
            }
            PhoneDraftInput.PLAN, PhoneDraftInput.QUESTION -> {
                require(queueRevision == null && answer != null && draft.context.isEmpty() && draft.text == text &&
                    text.length in 1..editor.kind.textLimit && validText(text))
            }
        }
    }

    private fun sourceJson(source: PhoneOfflineSource): JSONObject {
        validateSource(source)
        return JSONObject().put("receiver", source.receiver).put("controller", source.target.controllerId)
            .put("subject", source.target.subjectId).put("name", source.name).put("agent", source.agent).put("project", source.project)
    }

    private fun parseSource(json: JSONObject) = PhoneOfflineSource(json.getString("receiver"),
        PhoneControlTarget(json.getString("controller"), json.getString("subject")),
        json.getString("name"), json.getString("agent"), json.getString("project")).also(::validateSource)

    private fun validText(value: String): Boolean {
        var index = 0
        while (index < value.length) {
            val character = value[index++]
            if (Character.isHighSurrogate(character)) {
                if (index == value.length || !Character.isLowSurrogate(value[index++])) return false
            } else if (Character.isLowSurrogate(character)) return false
        }
        return true
    }

    private fun validateSource(source: PhoneOfflineSource) {
        phoneControlHex(source.receiver, 32)
        require(source.target.controllerId != "00".repeat(16) && source.target.subjectId != "00".repeat(16))
        require(listOf(source.name, source.agent, source.project).all { '\u0000' !in it && it.toByteArray(Charsets.UTF_8).size <= 512 })
    }

    companion object {
        const val MAX_DRAFT_BYTES = 8 * 1024 * 1024
        const val MAX_DRAFTS = 128
        private const val MAX_TOTAL_BYTES = 64L * 1024 * 1024
        // Even the shortest encoded selection exceeds 32 bytes; the byte quota is tighter.
        private const val MAX_SELECTIONS = MAX_DRAFT_BYTES / 32
        private const val NONCE_BYTES = 12
        private const val OVERHEAD = NONCE_BYTES + 16
    }
}

package dev.louiselm.capture

import java.io.IOException
import java.security.MessageDigest
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class PhoneDraftStoreTest {
    @get:Rule val temporary = TemporaryFolder()
    private val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
    private val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)), "session", "agent", "project")
    private val page = PhoneControlReply.SessionPage(source.target.controllerId, source.target.subjectId, "33".repeat(16), 4, "ready",
        listOf(PhoneControlEntry.Message(1, "assistant", "frozen private context", false)), 0, true,
        PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))

    @Test fun deleteFencesLateWritesAndOnlyLatestGroupCanUndo() {
        val root = temporary.newFolder()
        val store = PhoneDraftStore(root)
        val a = PhoneDraft(source, "first", listOf(PhoneDraftSelection(source, page)))
        val b = a.copy(source = source.copy(receiver = "bb".repeat(32)), text = "second")
        for (draft in listOf(a, b)) assertEquals(PhoneDraftSave.SAVED, store.save(draft, key) { true })
        val late = requireNotNull(store.sealDraft(a.copy(text = "old save"), key))
        val other = requireNotNull(store.sealDraft(b, key))
        assertFalse(store.deleteSaved(listOf(a, b.copy(text = "stale")), key) { true })
        assertEquals(2, store.list(key).drafts.size)
        assertTrue(store.deleteSaved(listOf(a), key) { true })
        assertEquals(PhoneDraftSave.CONFLICT, store.saveSealed(late))
        assertEquals(PhoneDraftSave.SAVED, store.saveSealed(other))
        assertTrue(store.deleteSaved(listOf(b), key) { true })
        assertFalse(store.undoSaved(key) { false })
        assertTrue(PhoneDraftStore(root).list(key).drafts.isEmpty())
        assertTrue(store.undoSaved(key) { true })
        assertEquals(listOf(b), PhoneDraftStore(root).list(key).drafts)
        assertFalse(store.undoSaved(key) { true })
    }

    @Test fun clearingAnEditorFencesItsQueuedSealedWrites() {
        val store = PhoneDraftStore(temporary.newFolder())
        val draft = PhoneDraft(source, "saved", emptyList())
        assertEquals(PhoneDraftSave.SAVED, store.save(draft, key) { true })
        val late = requireNotNull(store.sealDraft(draft.copy(text = "queued"), key))
        assertTrue(store.discard(source, key) { true })
        assertEquals(PhoneDraftSave.CONFLICT, store.saveSealed(late))
        val firstSave = requireNotNull(store.sealDraft(draft, key))
        assertTrue(store.discard(source, key) { true })
        assertEquals(PhoneDraftSave.CONFLICT, store.saveSealed(firstSave))
        assertTrue(store.list(key).drafts.isEmpty())
    }

    @Test fun missingCiphertextCannotPartlyRestoreAGroup() {
        val root = temporary.newFolder()
        val store = PhoneDraftStore(root)
        val a = PhoneDraft(source, "first", emptyList())
        val b = a.copy(source = source.copy(receiver = "bb".repeat(32)))
        for (draft in listOf(a, b)) assertEquals(PhoneDraftSave.SAVED, store.save(draft, key) { true })
        assertTrue(store.deleteSaved(listOf(a, b), key) { true })
        assertTrue(root.resolve(".deleted/${store.id(a.source)}.draft").delete())
        assertFalse(store.undoSaved(key) { true })
        assertTrue(store.list(key).drafts.isEmpty())
        assertFalse(PhoneDraftStore(root).undoSaved(key) { true })
    }

    @Test fun recoveryRollsBackPartialDeleteAndCompletesPartialUndo() {
        val root = temporary.newFolder()
        val store = PhoneDraftStore(root)
        val a = PhoneDraft(source, "first", listOf(PhoneDraftSelection(source, page)))
        val b = a.copy(source = source.copy(receiver = "bb".repeat(32)))
        for (draft in listOf(a, b)) store.save(draft, key) { true }
        val recovery = root.resolve(".restoring")
        assertTrue(recovery.mkdir())
        val file = root.resolve("${store.id(source)}.draft")
        assertTrue(file.renameTo(recovery.resolve(file.name)))
        assertEquals(setOf(a, b), PhoneDraftStore(root).list(key).drafts.toSet())
        assertTrue(store.deleteSaved(listOf(a, b), key) { true })
        assertTrue(root.resolve(".deleted").renameTo(recovery))
        assertTrue(recovery.resolve(file.name).renameTo(file))
        assertEquals(setOf(a, b), PhoneDraftStore(root).list(key).drafts.toSet())
    }

    @Test fun encryptedDraftSurvivesRestartAndFailedReplacement() {
        val root = temporary.newFolder()
        val original = PhoneDraft(source, "private instruction", listOf(PhoneDraftSelection(source, page)))
        assertEquals(PhoneDraftSave.SAVED, PhoneDraftStore(root).save(original, key) { true })
        assertFalse(root.walk().filter { it.isFile }.any { it.readBytes().toString(Charsets.ISO_8859_1).contains("private") })
        assertEquals(PhoneDraftSave.CANCELLED, PhoneDraftStore(root).save(original.copy(text = "new"), key) { false })
        assertEquals(listOf(original), PhoneDraftStore(root).list(key).drafts)
        assertEquals("frozen private context", (PhoneDraftStore(root).list(key).drafts.single().context.single().page.entries.single() as PhoneControlEntry.Message).text)
    }

    @Test fun confirmationConsumesOnlyTheExactStoredVersion() {
        val root = temporary.newFolder()
        val original = PhoneDraft(source, "reviewed", listOf(PhoneDraftSelection(source, page)))
        val store = PhoneDraftStore(root)
        assertEquals(PhoneDraftSave.SAVED, store.save(original, key) { true })
        val reference = PhoneSubmittedDraft(store.id(source), requireNotNull(store.revision(original, key)))
        assertEquals(PhoneDraftSettlement.CANCELLED, store.settle(reference, key) { false })
        val newer = original.copy(text = "reviewed and edited")
        assertEquals(PhoneDraftSave.SAVED, store.save(newer, key) { true })
        assertEquals(PhoneDraftSettlement.DIFFERENT, PhoneDraftStore(root).settle(reference, key) { true })
        assertEquals(newer, store.list(key).drafts.single())
        assertTrue(store.discard(source, key) { true })
        assertEquals(PhoneDraftSettlement.MISSING, store.settle(reference, key) { true })
        val uninitialized = PhoneDraftStore(temporary.newFolder())
        assertThrows(IOException::class.java) { uninitialized.settle(reference, key) { true } }
        assertEquals(PhoneDraftSave.SAVED, store.save(original, key) { true })
        assertEquals(PhoneDraftSettlement.DIFFERENT, store.settle(reference, key) { true })
        val replacement = PhoneSubmittedDraft(store.id(source), requireNotNull(store.revision(original, key)))
        assertEquals(PhoneDraftSettlement.CONSUMED, store.settle(replacement, key) { true })
        assertTrue(store.list(key).drafts.isEmpty())
    }

    @Test fun interruptedSubmissionTransferRetainsReviewedTextAndNeverConsumesTheNextVersion() {
        val root = temporary.newFolder()
        val store = PhoneDraftStore(root)
        val original = PhoneDraft(source, "reviewed instruction", listOf(PhoneDraftSelection(source, page)))
        val wire = "reviewed instruction\n\nExact frozen context"
        assertEquals(PhoneDraftSave.SAVED, store.save(original, key) { true })
        val reference = PhoneSubmittedDraft(store.id(source), requireNotNull(store.revision(original, key)))
        assertEquals(null, store.retainSubmission(original, wire, key) { false })
        val submitted = requireNotNull(store.retainSubmission(original, wire, key) { true })
        assertEquals(reference, store.submittedReference(submitted))
        assertEquals(null, store.retainSubmission(original, wire, key) { true })
        assertFalse(root.walk().filter { it.isFile }.any {
            it.readBytes().toString(Charsets.ISO_8859_1).contains(wire)
        })
        // Process loss after preserving the text but before the local transfer callback.
        val reopened = PhoneDraftStore(root)
        val listing = reopened.list(key)
        assertTrue(listing.drafts.isEmpty())
        assertEquals(mapOf(reference to submitted), listing.submissions)
        assertEquals(wire, listing.submissions.getValue(reference).submitted?.text)
        assertEquals(original, listing.submissions.getValue(reference).copy(submitted = null))
        val next = original.copy()
        assertEquals(PhoneDraftSave.SAVED, reopened.save(next, key) { true })
        assertFalse(reference.revision == reopened.revision(next, key))
        assertEquals(PhoneDraftSettlement.CANCELLED, reopened.settle(reference, key) { false })
        assertEquals(PhoneDraftSettlement.SUBMISSION_CONSUMED, reopened.settle(reference, key) { true })
        assertEquals(listOf(next), reopened.list(key).drafts)
        assertTrue(reopened.list(key).submissions.isEmpty())
    }

    @Test fun preReservationRefusalRestoresEditorEvenIfReloadHasSeparatedIt() {
        val root = temporary.newFolder()
        val store = PhoneDraftStore(root)
        val original = PhoneDraft(source, "not sent", emptyList())
        assertEquals(PhoneDraftSave.SAVED, store.save(original, key) { true })
        val submitted = requireNotNull(store.retainSubmission(original, original.text, key) { true })
        val reference = requireNotNull(store.submittedReference(submitted))
        val reopened = PhoneDraftStore(root)
        assertTrue(reopened.list(key).drafts.isEmpty())
        assertTrue(store.abandonSubmission(reference, key) { true })
        assertEquals(listOf(original), reopened.list(key).drafts)
        assertTrue(reopened.list(key).submissions.isEmpty())
    }

    @Test fun interruptedQueueSubmissionKeepsExactTargetAndRevisionBesideAnIdenticalNextEdit() {
        val root = temporary.newFolder()
        val store = PhoneDraftStore(root)
        val entry = "ab".repeat(16)
        val original = PhoneDraft(source, "replace this exact waiting instruction", emptyList(), PhoneDraftEditor(PhoneDraftInput.QUEUE, entry))
        val id = store.id(source, original.editor)
        assertEquals(PhoneDraftSave.SAVED, store.save(original, key) { true })
        val stale = PhoneSubmittedDraft(id, requireNotNull(store.revision(original, key)))
        assertEquals(PhoneDraftSave.SAVED, store.save(original, key) { true })
        val reference = PhoneSubmittedDraft(id, requireNotNull(store.revision(original, key)))
        assertFalse(stale == reference)
        assertEquals(null, store.retainSubmission(original, original.text, key, stale, 7) { true })
        assertEquals(null, store.retainSubmission(original, original.text, key, reference, 7) { false })
        val retained = requireNotNull(store.retainSubmission(original, original.text, key, reference, 7) { true })
        assertEquals(reference, store.submittedReference(retained))
        assertEquals(7L, retained.submitted?.queueRevision)
        assertFalse(root.walk().filter { it.isFile }.any { it.readBytes().toString(Charsets.ISO_8859_1).contains(original.text) })
        // Crash after publication, before separating the old editable ciphertext.
        val reopened = PhoneDraftStore(root)
        assertTrue(reopened.list(key).drafts.isEmpty())
        assertEquals(mapOf(reference to retained), reopened.list(key).submissions)
        val next = requireNotNull(reopened.sealDraft(original, key))
        assertEquals(PhoneDraftSave.SAVED, reopened.saveSealed(next))
        assertFalse(reference.revision == reopened.revision(original, key))
        val action = PendingPhoneAction("aa".repeat(16), source.receiver, source.target.controllerId, source.target.subjectId,
            7, phoneControlHex(MessageDigest.getInstance("SHA-256").digest(phoneControlQueuePayload(7, entry, text = original.text))),
            "cc".repeat(16), 1, "dd".repeat(16), 7, textDrafts = listOf(reference))
        assertThrows(IOException::class.java) { reopened.settle(reference, key, action.copy(expectedRevision = 8)) { true } }
        assertThrows(IOException::class.java) { reopened.settle(reference, key, action.copy(subjectId = "ff".repeat(16))) { true } }
        assertThrows(IOException::class.java) { reopened.settle(reference, key, action.copy(payloadHash = "ef".repeat(32))) { true } }
        assertThrows(IOException::class.java) { reopened.settle(reference, key) { true } }
        assertEquals(PhoneDraftSettlement.CANCELLED, reopened.settle(reference, key, action) { false })
        assertEquals(mapOf(reference to retained), reopened.list(key).submissions)
        assertEquals(PhoneDraftSettlement.SUBMISSION_CONSUMED, reopened.settle(reference, key, action) { true })
        assertTrue(reopened.list(key).submissions.isEmpty())
        assertEquals(listOf(original), reopened.list(key).drafts)
    }

    @Test fun answerCopyRequiresTheExactReviewedResponseAndLocalReferenceToSettle() {
        val store = PhoneDraftStore(temporary.newFolder())
        val original = PhoneDraft(source, "reviewed note", emptyList(), PhoneDraftEditor(PhoneDraftInput.QUESTION, "14"))
        assertEquals(PhoneDraftSave.SAVED, store.save(original, key) { true })
        val reference = PhoneSubmittedDraft(store.id(source, original.editor), requireNotNull(store.revision(original, key)))
        val response = JSONObject("""{"outcome":"accepted","selections":[{"options":[]},{"options":[],"notes":"reviewed note"}]}""")
        val hash = phoneControlHex(MessageDigest.getInstance("SHA-256").digest(phoneControlInteractionPayload(13, response)))
        val binding = PhoneDraftAnswerBinding(7, hash)
        val retained = requireNotNull(store.retainSubmission(original, original.text, key, reference, answer = binding) { true })
        val action = PendingPhoneAction("aa".repeat(16), source.receiver, source.target.controllerId, source.target.subjectId,
            4, hash, "cc".repeat(16), 1, "dd".repeat(16), 7, textDrafts = listOf(reference))

        assertThrows(IOException::class.java) { store.settle(reference, key, action.copy(expectedRevision = 8)) { true } }
        assertThrows(IOException::class.java) { store.settle(reference, key, action.copy(payloadHash = "ab".repeat(32))) { true } }
        assertThrows(IOException::class.java) { store.settle(reference, key, action.copy(textDrafts = emptyList())) { true } }
        assertEquals(mapOf(reference to retained), store.list(key).submissions)
        assertEquals(PhoneDraftSettlement.SUBMISSION_CONSUMED, store.settle(reference, key, action) { true })
        assertTrue(store.list(key).submissions.isEmpty())
    }

    @Test fun limitsAndCorruptionNeverEvictOtherDrafts() {
        val root = temporary.newFolder()
        val store = PhoneDraftStore(root)
        val first = PhoneDraft(source, "retained", emptyList())
        assertEquals(PhoneDraftSave.SAVED, store.save(first, key) { true })
        assertEquals(PhoneDraftSave.BYTE_LIMIT, store.save(first.copy(text = "x".repeat(8 * 1024 * 1024)), key) { true })
        assertEquals(listOf(first), store.list(key).drafts)
        val another = first.copy(source = source.copy(target = PhoneControlTarget("11".repeat(16), "44".repeat(16))))
        assertEquals(PhoneDraftSave.SAVED, store.save(another, key) { true })
        val oldFile = root.listFiles()!!.single { it.name == "${store.id(first.source)}.draft" }
        oldFile.writeBytes(byteArrayOf(1, 2, 3))
        val listing = store.list(key)
        assertEquals(listOf(another), listing.drafts)
        assertEquals(1, listing.damaged.size)
        assertEquals(PhoneDraftSave.DAMAGED, store.save(first, key) { true })
        assertTrue(oldFile.exists())
        assertEquals(listOf(another), store.list(key).drafts)
    }

    @Test fun sealedScreenOffWritesCannotOverwriteUnverifiedOrRetiredCiphertext() {
        val root = temporary.newFolder()
        val store = PhoneDraftStore(root)
        val original = PhoneDraft(source, "saved", emptyList())
        assertEquals(PhoneDraftSave.SAVED, store.save(original, key) { true })
        val newer = original.copy(text = "typed just before locking")
        val sealed = requireNotNull(store.sealDraft(newer, key))
        assertFalse(sealed.ciphertext.toString(Charsets.ISO_8859_1).contains(newer.text))
        val other = PhoneDraftStore(root)
        val changed = original.copy(text = "newer durable edit")
        assertEquals(PhoneDraftSave.SAVED, other.save(changed, key) { true })
        assertEquals(PhoneDraftSave.DAMAGED, store.saveSealed(sealed))
        assertEquals(listOf(changed), other.list(key).drafts)
        // A fresh authenticated listing permits replacing that exact record.
        assertEquals(listOf(changed), store.list(key).drafts)
        assertEquals(PhoneDraftSave.SAVED, store.saveSealed(sealed))
        assertEquals(listOf(newer), other.list(key).drafts)
        other.resetLost()
        assertEquals(PhoneDraftSave.DAMAGED, store.saveSealed(sealed))
        assertTrue(other.list(key).drafts.isEmpty())
    }
    @Test fun exactDraftAndTotalByteLimitsKeepAllSavedRecords() {
        val root = temporary.newFolder()
        val store = PhoneDraftStore(root)
        val first = PhoneDraft(source, "", emptyList())
        assertEquals(PhoneDraftSave.SAVED, store.save(first, key) { true })
        val file = java.io.File(root, "${store.id(source)}.draft")
        val length = 8 * 1024 * 1024 - file.length().toInt()
        val full = "x".repeat(length)
        assertEquals(PhoneDraftSave.SAVED, store.save(first.copy(text = full), key) { true })
        assertEquals(8L * 1024 * 1024, file.length())
        assertEquals(PhoneDraftSave.BYTE_LIMIT, store.save(first.copy(text = full + "x"), key) { true })
        assertEquals(8L * 1024 * 1024, file.length())
        for (index in 1..7) {
            val next = first.copy(source = source.copy(target = PhoneControlTarget(source.target.controllerId, "%032x".format(index))))
            assertEquals(PhoneDraftSave.SAVED, store.save(next.copy(text = full), key) { true })
        }
        val extra = first.copy(source = source.copy(target = PhoneControlTarget(source.target.controllerId, "%032x".format(8))))
        assertEquals(PhoneDraftSave.BYTE_LIMIT, store.save(extra.copy(text = "more"), key) { true })
        assertEquals(8, root.listFiles()!!.count { it.name.endsWith(".draft") })
        assertEquals(8, store.list(key).drafts.size)
        assertEquals(PhoneDraftSave.SAVED, store.save(first.copy(text = "smaller"), key) { true })
        assertEquals(PhoneDraftSave.SAVED, store.save(extra.copy(text = "more"), key) { true })
        assertEquals(9, root.listFiles()!!.count { it.name.endsWith(".draft") })
    }

    @Test fun exactCountLimitRequiresExplicitDiscard() {
        val root = temporary.newFolder()
        val store = PhoneDraftStore(root)
        fun draft(index: Int) = PhoneDraft(source.copy(target = PhoneControlTarget(source.target.controllerId, "%032x".format(index))), "work", emptyList())
        for (index in 1..128) assertEquals(PhoneDraftSave.SAVED, store.save(draft(index), key) { true })
        assertEquals(PhoneDraftSave.COUNT_LIMIT, store.save(draft(129), key) { true })
        assertEquals(128, store.list(key).drafts.size)
        assertTrue(store.discard(draft(1).source, key) { true })
        assertEquals(PhoneDraftSave.SAVED, store.save(draft(129), key) { true })
        assertEquals(128, store.list(key).drafts.size)
    }

    @Test fun editorTargetsUseTheSameCountQuotaWithoutReplacingTheComposer() {
        val root = temporary.newFolder()
        val store = PhoneDraftStore(root)
        val composer = PhoneDraft(source, "composer", emptyList())
        val queue = composer.copy(text = "replace", editor = PhoneDraftEditor(PhoneDraftInput.QUEUE, "ab".repeat(16)))
        val plan = composer.copy(text = "feedback", editor = PhoneDraftEditor(PhoneDraftInput.PLAN, "7"))
        val question = composer.copy(text = "notes", editor = PhoneDraftEditor(PhoneDraftInput.QUESTION, "7"))
        val editors = listOf(composer, queue, plan, question)
        assertEquals(4, editors.map { store.id(it.source, it.editor) }.distinct().size)
        for (draft in editors) assertEquals(PhoneDraftSave.SAVED, store.save(draft, key) { true })
        assertEquals(editors.toSet(), PhoneDraftStore(root).list(key).drafts.toSet())
        for (index in 1..124) {
            val another = composer.copy(source = source.copy(target = PhoneControlTarget(source.target.controllerId, "%032x".format(index))))
            assertEquals(PhoneDraftSave.SAVED, store.save(another, key) { true })
        }
        val extra = question.copy(editor = PhoneDraftEditor(PhoneDraftInput.QUESTION, "8"))
        assertEquals(PhoneDraftSave.COUNT_LIMIT, store.save(extra, key) { true })
        val reference = PhoneSubmittedDraft(store.id(queue.source, queue.editor), requireNotNull(store.revision(queue, key)))
        assertEquals(null, store.retainSubmission(queue, queue.text, key, reference, 7) { true })
        assertTrue(store.list(key).submissions.isEmpty())
        assertEquals(128, store.list(key).drafts.size)
        assertTrue(store.discard(queue.source, key, queue.editor) { true })
        assertEquals(PhoneDraftSave.SAVED, store.save(extra, key) { true })
        assertTrue(store.list(key).drafts.containsAll(listOf(composer, plan, question, extra)))
        assertFalse(root.walk().filter { it.isFile }.any { it.readBytes().toString(Charsets.ISO_8859_1).contains("feedback") })
    }

    @Test fun completedEditorReferenceCannotConsumeAnotherKindOrSession() {
        val store = PhoneDraftStore(temporary.newFolder())
        val plan = PhoneDraft(source, "feedback", emptyList(), PhoneDraftEditor(PhoneDraftInput.PLAN, "12"))
        val composer = PhoneDraft(source, "instruction", emptyList())
        assertEquals(PhoneDraftSave.SAVED, store.save(plan, key) { true })
        assertEquals(PhoneDraftSave.SAVED, store.save(composer, key) { true })
        val reference = PhoneSubmittedDraft(store.id(plan.source, plan.editor), requireNotNull(store.revision(plan, key)))
        val other = PhoneSubmittedDraft(store.id(composer.source), requireNotNull(store.revision(composer, key)))
        val action = PendingPhoneAction("aa".repeat(16), source.receiver, source.target.controllerId, source.target.subjectId,
            4, "bb".repeat(32), "cc".repeat(16), 1, "dd".repeat(16), 2, textDrafts = listOf(reference))
        assertThrows(IOException::class.java) { store.settle(reference, key, action.copy(subjectId = "ff".repeat(16))) { true } }
        assertThrows(IOException::class.java) { store.settle(reference, key, action.copy(action = 7)) { true } }
        assertThrows(IOException::class.java) { store.settle(other, key, action.copy(textDrafts = listOf(other))) { true } }
        assertThrows(IOException::class.java) { store.settle(reference, key) { true } }
        assertEquals(setOf(plan, composer), store.list(key).drafts.toSet())
        assertEquals(PhoneDraftSettlement.CONSUMED, store.settle(reference, key, action) { true })
        assertEquals(listOf(composer), store.list(key).drafts)
    }

    @Test fun malformedUnicodeCannotReplaceTheLastSavedVersion() {
        val store = PhoneDraftStore(temporary.newFolder())
        val original = PhoneDraft(source, "safe", emptyList())
        assertEquals(PhoneDraftSave.SAVED, store.save(original, key) { true })
        assertEquals(PhoneDraftSave.INVALID, store.save(original.copy(text = "bad\uD800"), key) { true })
        assertEquals(listOf(original), store.list(key).drafts)
    }

    @Test fun selectionCountDoesNotImposeASeparateHiddenLimit() {
        val store = PhoneDraftStore(temporary.newFolder())
        val selections = List(1025) { PhoneDraftSelection(source, page) }
        val draft = PhoneDraft(source, "work", selections)
        assertEquals(PhoneDraftSave.SAVED, store.save(draft, key) { true })
        assertEquals(draft, store.list(key).drafts.single())
    }

}

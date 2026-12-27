package dev.louiselm.capture

import java.io.File
import android.media.MediaMetadataRetriever
import android.os.Build
import java.security.AlgorithmParameters
import java.security.InvalidAlgorithmParameterException
import java.security.InvalidKeyException
import java.security.Key
import java.security.Provider
import java.security.SecureRandom
import java.security.Security
import java.security.spec.AlgorithmParameterSpec
import javax.crypto.Cipher
import javax.crypto.CipherSpi
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowMediaMetadataRetriever

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class PhoneVoiceStoreTest {
    @Test fun onlyIdleSessionOriginalsCanBeDeletedAndRestartFinishesCleanup() {
        val app = RuntimeEnvironment.getApplication()
        val key = SecretKeySpec(ByteArray(32) { 9 }, "AES")
        val store = PhoneVoiceStore(app) { key }
        val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)), "", "agent", "/project")
        fun begin() = store.begin(source, PhoneDraftStore(app.filesDir).id(source), "33".repeat(32)).also {
            it.recording.file.writeBytes(byteArrayOf(1, 2, 3))
        }
        val home = CaptureStore(app)
        val note = home.begin()
        note.file.writeBytes(byteArrayOf(4))
        val kept = home.complete(note, 100, null)
        val a = store.finish(begin(), 100, false)
        val b = begin()
        assertFalse(store.deleteSaved(listOf(a.id, b.recording.id)) { true })
        val job = store.finish(b, 100, true)
        assertFalse(store.deleteSaved(listOf(a.id, job.id)) { true })
        assertTrue(a.audio.exists())
        assertTrue(store.markSubmitted(job.id) { true })
        assertFalse(store.deleteSaved(listOf(job.id)) { true })
        assertTrue(store.markReady(job.id) { true })
        assertTrue(store.deleteSaved(listOf(job.id)) { true })
        assertFalse(job.audio.exists())
        val root = app.filesDir.resolve("phone-voice-v1")
        val deleted = root.resolve(".deleted")
        assertTrue(deleted.mkdir())
        assertTrue(root.resolve("${a.id}.voice").renameTo(deleted.resolve("${a.id}.voice")))
        assertTrue(PhoneVoiceStore(app) { key }.list().records.isEmpty())
        assertFalse(a.audio.exists())
        assertTrue(kept.audio.exists())
    }

    @Test fun metadataUsesProviderGeneratedIvsForPreparationAndUpdates() {
        val context = RuntimeEnvironment.getApplication()
        val material = SecretKeySpec(ByteArray(32) { 9 }, "AES")
        val key = VoiceMetadataFixtureKey(material)
        val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)),
            "private session", "agent", "project")
        val draftId = PhoneDraftStore(File(context.filesDir, "phone-drafts-v1")).id(source)
        val revision = "33".repeat(32)
        val audio = byteArrayOf(1, 2, 3)
        val provider = VoiceMetadataFixtureProvider()
        assertEquals(1, Security.insertProviderAt(provider, 1))
        try {
            val store = PhoneVoiceStore(context) { key }
            val pending = store.begin(source, draftId, revision)
            val id = pending.recording.id
            val initial = PhoneVoiceRecord(id, source, draftId, revision, PhoneVoiceIntent.UNDECIDED, null)
            val original = try {
                assertEquals(initial, store.list().records.single())
                pending.recording.file.writeBytes(audio)
                store.finish(pending, 10, requested = true)
            } finally {
                pending.lease.close()
            }
            val reopened = PhoneVoiceStore(context) { key }
            val requested = initial.copy(intent = PhoneVoiceIntent.REQUESTED, audio = original)
            assertEquals(requested, reopened.list().records.single())
            assertTrue(reopened.markSubmitted(id) { true })
            val listing = PhoneVoiceStore(context) { key }.list()
            assertEquals(0, listing.damaged)
            val accepted = listing.records.single()
            assertEquals(requested.copy(intent = PhoneVoiceIntent.ACCEPTED), accepted)
            assertArrayEquals(audio, requireNotNull(accepted.audio).audio.readBytes())

            // The existing v1 layout is a 12-byte IV followed by ciphertext and a 128-bit tag.
            val bytes = File(context.filesDir, "phone-voice-v1/$id.voice").readBytes()
            val cipher = Cipher.getInstance("AES/GCM/NoPadding", "SunJCE")
            cipher.init(Cipher.DECRYPT_MODE, material, GCMParameterSpec(128, bytes, 0, 12))
            cipher.updateAAD(id.toByteArray(Charsets.US_ASCII))
            val json = JSONObject(String(cipher.doFinal(bytes, 12, bytes.size - 12), Charsets.UTF_8))
            assertEquals(1, json.getInt("v"))
            assertEquals(PhoneVoiceIntent.ACCEPTED.name, json.getString("intent"))
        } finally {
            Security.removeProvider(provider.name)
        }
    }

    @Test fun cancellationAndRetryIntentsSurviveRestartAndCannotReopenADiscardedJob() {
        val context = RuntimeEnvironment.getApplication()
        val key = SecretKeySpec(ByteArray(32) { 9 }, "AES")
        val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)), "session", "agent", "project")
        val other = source.copy(target = PhoneControlTarget("11".repeat(16), "33".repeat(16)))
        val drafts = PhoneDraftStore(File(context.filesDir, "phone-drafts-v1"))
        val store = PhoneVoiceStore(context) { key }
        fun capture(destination: PhoneOfflineSource): String {
            val pending = store.begin(destination, drafts.id(destination), "33".repeat(32))
            pending.recording.file.writeBytes(byteArrayOf(1, 2, 3))
            store.finish(pending, 1, true)
            return pending.recording.id
        }
        val first = capture(source)
        val second = capture(other)
        assertTrue(store.markSubmitted(first) { true })
        val operation = "55".repeat(16)
        assertTrue(store.requestRetry(first, operation) { true })
        assertEquals(operation, PhoneVoiceStore(context) { key }.list().records.single { it.id == first }.retryOperation)
        assertFalse(store.requestCancellationForDraft(source) { false })
        assertTrue(store.requestCancellationForDraft(source) { true })
        val reopened = PhoneVoiceStore(context) { key }
        assertEquals(PhoneVoiceIntent.CANCEL_PENDING, reopened.list().records.single { it.id == first }.intent)
        assertEquals(PhoneVoiceIntent.REQUESTED, reopened.list().records.single { it.id == second }.intent)
        assertFalse(reopened.markSubmitted(first) { true })
        assertFalse(reopened.markRetried(first, operation) { true })
        assertTrue(reopened.markCancelled(first) { true })
        assertEquals(PhoneVoiceIntent.CANCELLED, PhoneVoiceStore(context) { key }.list().records.single { it.id == first }.intent)
        assertArrayEquals(byteArrayOf(1, 2, 3), requireNotNull(reopened.list().records.single { it.id == first }.audio).audio.readBytes())
    }

    @Test @Config(sdk = [30, 34, 35, 37])
    fun metadataKeyAvoidsOlderAndroidLockScreenDeletion() {
        val spec = phoneVoiceMetadataKeySpec()
        assertEquals(Build.VERSION.SDK_INT >= 35, spec.isUnlockedDeviceRequired)
        assertFalse(spec.isUserAuthenticationRequired)
        assertTrue(spec.isRandomizedEncryptionRequired)
        assertEquals(256, spec.keySize)
    }

    @Test fun validEscapedSourceLabelsRemainReadable() {
        val context = RuntimeEnvironment.getApplication()
        val key = SecretKeySpec(ByteArray(32) { 9 }, "AES")
        val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)),
            "\u0001".repeat(512), "\u0002".repeat(512), "\u0003".repeat(512))
        val store = PhoneVoiceStore(context) { key }
        val pending = store.begin(source, PhoneDraftStore(File(context.filesDir, "phone-drafts-v1")).id(source), "33".repeat(32))
        pending.recording.file.writeBytes(byteArrayOf(1))
        store.finish(pending, 1, true)
        assertEquals(source, store.list().records.single().source)
    }

    @Test fun voiceHistoryPagesWithoutDroppingOriginals() {
        val context = RuntimeEnvironment.getApplication()
        val key = SecretKeySpec(ByteArray(32) { 9 }, "AES")
        val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)), "session", "agent", "project")
        val store = PhoneVoiceStore(context) { key }
        val draftId = PhoneDraftStore(File(context.filesDir, "phone-drafts-v1")).id(source)
        repeat(51) {
            val pending = store.begin(source, draftId, "33".repeat(32))
            pending.recording.file.writeBytes(byteArrayOf(1))
            store.finish(pending.copy(recording = pending.recording.copy(recordedAtMs = 51L - it)), 1, requested = true)
        }
        val first = store.list()
        val second = store.list(requireNotNull(first.next))
        assertEquals(50, first.records.size)
        assertEquals(1, second.records.size)
        assertEquals(null, second.next)
        assertEquals(51, (first.records + second.records).map { it.id }.toSet().size)
        assertEquals((51L downTo 1L).toList(), (first.records + second.records).map { it.audio?.recordedAtMs })
        assertTrue((first.records + second.records).all { it.audio != null })
    }

    @Test fun restartRecoversFinalizedAudioButDoesNotPublishAnActiveRecorder() {
        val context = RuntimeEnvironment.getApplication()
        val key = SecretKeySpec(ByteArray(32) { 9 }, "AES")
        val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)), "session", "agent", "project")
        val store = PhoneVoiceStore(context) { key }
        val pending = store.begin(source, PhoneDraftStore(File(context.filesDir, "phone-drafts-v1")).id(source), "33".repeat(32))
        pending.recording.file.writeBytes(byteArrayOf(7, 8, 9))
        ShadowMediaMetadataRetriever.addMetadata(pending.recording.file.absolutePath, MediaMetadataRetriever.METADATA_KEY_DURATION, "23")
        assertEquals(null, PhoneVoiceStore(context) { key }.list().records.single().audio)
        pending.lease.close() // Model the process-owned identity disappearing on process death.
        val recovered = PhoneVoiceStore(context) { key }.list().records.single()
        assertEquals(PhoneVoiceIntent.UNDECIDED, recovered.intent)
        assertArrayEquals(byteArrayOf(7, 8, 9), requireNotNull(recovered.audio).audio.readBytes())
        assertEquals(source, recovered.source)
    }

    @Test fun stoppedAndInterruptedOriginalsRemainSeparateAndAssociatedAfterRestart() {
        val context = RuntimeEnvironment.getApplication()
        val key = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        val voiceKey = SecretKeySpec(ByteArray(32) { 9 }, "AES")
        val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)), "private session", "agent", "project")
        val draft = PhoneDraftStore(File(context.filesDir, "phone-drafts-v1"))
        assertEquals(PhoneDraftSave.SAVED, draft.save(PhoneDraft(source, "", emptyList()), key) { true })
        val revision = requireNotNull(draft.revision(PhoneDraft(source, "", emptyList()), key))
        val store = PhoneVoiceStore(context) { voiceKey }
        val first = store.begin(source, draft.id(source), revision)
        first.recording.file.writeBytes(byteArrayOf(1, 2, 3))
        store.finish(first, 10, requested = true)
        val second = store.begin(source, draft.id(source), revision)
        second.recording.file.writeBytes(byteArrayOf(4, 5, 6))
        store.finish(second, 11, requested = false)

        val reopened = PhoneVoiceStore(context) { voiceKey }
        val records = reopened.list().records.associateBy { it.id }
        val stopped = requireNotNull(records[first.recording.id])
        val interrupted = requireNotNull(records[second.recording.id])
        assertEquals(source, stopped.source)
        assertEquals(draft.id(source), stopped.draftId)
        assertEquals(revision, stopped.draftRevision)
        assertEquals(PhoneVoiceIntent.REQUESTED, stopped.intent)
        assertEquals(PhoneVoiceIntent.UNDECIDED, interrupted.intent)
        assertArrayEquals(byteArrayOf(1, 2, 3), requireNotNull(stopped.audio).audio.readBytes())
        assertArrayEquals(byteArrayOf(4, 5, 6), requireNotNull(interrupted.audio).audio.readBytes())
        assertEquals(0, CaptureStore(context).queueStatus().pending)
        assertFalse(File(context.filesDir, "phone-voice-v1").walk().filter { it.isFile }
            .any { it.readBytes().toString(Charsets.ISO_8859_1).contains("private session") })

        assertFalse(reopened.choose(interrupted.id, true) { false })
        assertTrue(reopened.choose(interrupted.id, true) { true })
        assertEquals(PhoneVoiceIntent.REQUESTED, reopened.list().records.single { it.id == interrupted.id }.intent)
        assertArrayEquals(byteArrayOf(4, 5, 6), requireNotNull(reopened.list().records.single { it.id == interrupted.id }.audio).audio.readBytes())
        draft.resetLost()
        draft.installKey(SecretKeySpec(ByteArray(32) { 8 }, "AES"))
        assertEquals(source, reopened.list().records.single { it.id == interrupted.id }.source)
        File(context.filesDir, "phone-voice-v1/11111111-1111-4111-8111-111111111111.voice").writeBytes(byteArrayOf(1, 2, 3))
        File(context.filesDir, "phone-voice-v1/22222222-2222-4222-8222-222222222222.voice").writeBytes(ByteArray(16 * 1024 + 1))
        val isolated = reopened.list()
        assertEquals(2, isolated.damaged)
        assertEquals(2, isolated.records.size)
    }
}

// Model an opaque AndroidKeyStore key: JCE cannot fall back to a permissive
// provider after the fixture refuses a caller-supplied encryption IV.
private class VoiceMetadataFixtureKey(val material: SecretKey) : SecretKey {
    override fun getAlgorithm() = "AES"
    override fun getFormat(): String? = null
    override fun getEncoded(): ByteArray? = null
}

private class VoiceMetadataFixtureProvider : Provider("VoiceMetadataFixture", 1.0, "Randomized encryption required") {
    init {
        putService(object : Service(this, "Cipher", "AES/GCM/NoPadding", VoiceMetadataFixtureCipher::class.java.name,
            emptyList(), emptyMap()) {
            override fun supportsParameter(parameter: Any?) = parameter is VoiceMetadataFixtureKey
            override fun newInstance(constructorParameter: Any?) = VoiceMetadataFixtureCipher()
        })
    }
}

// Enforce the AndroidKeyStore initialization rule, then delegate real AES-GCM
// including IV generation, authentication and decryption to the JVM provider.
private class VoiceMetadataFixtureCipher : CipherSpi() {
    private val cipher = Cipher.getInstance("AES/GCM/NoPadding", "SunJCE")

    private fun material(key: Key): SecretKey =
        (key as? VoiceMetadataFixtureKey)?.material ?: throw InvalidKeyException("expected opaque fixture key")

    private fun rejectCallerIv(mode: Int, params: Any?) {
        if (mode == Cipher.ENCRYPT_MODE && params != null) {
            throw InvalidAlgorithmParameterException("caller-supplied IV forbidden for randomized encryption")
        }
    }

    override fun engineInit(mode: Int, key: Key, random: SecureRandom?) = cipher.init(mode, material(key), random)
    override fun engineInit(mode: Int, key: Key, params: AlgorithmParameterSpec?, random: SecureRandom?) {
        rejectCallerIv(mode, params)
        cipher.init(mode, material(key), params, random)
    }
    override fun engineInit(mode: Int, key: Key, params: AlgorithmParameters?, random: SecureRandom?) {
        rejectCallerIv(mode, params)
        cipher.init(mode, material(key), params, random)
    }

    override fun engineSetMode(mode: String) { require(mode == "GCM") }
    override fun engineSetPadding(padding: String) { require(padding == "NoPadding") }
    override fun engineGetBlockSize() = cipher.blockSize
    override fun engineGetOutputSize(inputLen: Int) = cipher.getOutputSize(inputLen)
    override fun engineGetIV() = cipher.iv
    override fun engineGetParameters() = cipher.parameters
    override fun engineUpdateAAD(src: ByteArray, offset: Int, len: Int) = cipher.updateAAD(src, offset, len)
    override fun engineUpdate(input: ByteArray, offset: Int, len: Int) = cipher.update(input, offset, len)
    override fun engineUpdate(input: ByteArray, offset: Int, len: Int, output: ByteArray, outputOffset: Int) =
        cipher.update(input, offset, len, output, outputOffset)
    override fun engineDoFinal(input: ByteArray, offset: Int, len: Int) = cipher.doFinal(input, offset, len)
    override fun engineDoFinal(input: ByteArray, offset: Int, len: Int, output: ByteArray, outputOffset: Int) =
        cipher.doFinal(input, offset, len, output, outputOffset)
}

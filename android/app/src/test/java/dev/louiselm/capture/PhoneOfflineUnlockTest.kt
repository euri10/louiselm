package dev.louiselm.capture

import java.io.File
import java.security.AlgorithmParameters
import java.security.GeneralSecurityException
import java.security.Key
import java.security.Provider
import java.security.SecureRandom
import java.security.spec.AlgorithmParameterSpec
import android.content.Context
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.util.Base64
import javax.crypto.Cipher
import javax.crypto.CipherSpi
import javax.crypto.IllegalBlockSizeException
import javax.crypto.spec.SecretKeySpec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

// KeyMint requires authentication for updateAad as well as doFinal. Android's
// CipherSpi defers a rejected update until doFinal; use a real AES delegate for
// the ciphertext while modeling that operation-bound authorization boundary.
private class AuthBoundCipherSpi : CipherSpi() {
    private val delegate = Cipher.getInstance("AES/GCM/NoPadding")
    var authenticated = false
    private var rejected = false

    override fun engineSetMode(mode: String) = Unit
    override fun engineSetPadding(padding: String) = Unit
    override fun engineGetBlockSize(): Int = delegate.blockSize
    override fun engineGetOutputSize(inputLen: Int): Int = delegate.getOutputSize(inputLen)
    override fun engineGetIV(): ByteArray = delegate.iv
    override fun engineGetParameters(): AlgorithmParameters? = delegate.parameters
    override fun engineInit(opmode: Int, key: Key, random: SecureRandom) = delegate.init(opmode, key, random)
    override fun engineInit(opmode: Int, key: Key, params: AlgorithmParameterSpec, random: SecureRandom) =
        delegate.init(opmode, key, params, random)
    override fun engineInit(opmode: Int, key: Key, params: AlgorithmParameters, random: SecureRandom) =
        delegate.init(opmode, key, params, random)
    override fun engineUpdate(input: ByteArray, offset: Int, length: Int): ByteArray? = delegate.update(input, offset, length)
    override fun engineUpdate(input: ByteArray, offset: Int, length: Int, output: ByteArray, outputOffset: Int): Int =
        delegate.update(input, offset, length, output, outputOffset)
    override fun engineUpdateAAD(input: ByteArray, offset: Int, length: Int) {
        if (!authenticated) rejected = true else delegate.updateAAD(input, offset, length)
    }
    override fun engineDoFinal(input: ByteArray, offset: Int, length: Int): ByteArray {
        if (!authenticated || rejected) throw IllegalBlockSizeException("authentication required")
        return delegate.doFinal(input, offset, length)
    }
    override fun engineDoFinal(input: ByteArray, offset: Int, length: Int, output: ByteArray, outputOffset: Int): Int {
        if (!authenticated || rejected) throw IllegalBlockSizeException("authentication required")
        return delegate.doFinal(input, offset, length, output, outputOffset)
    }
}

private class AuthBoundCipher(spi: AuthBoundCipherSpi) :
    Cipher(spi, object : Provider("auth-bound-test", 1.0, "test") {}, "AES/GCM/NoPadding")

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class PhoneOfflineUnlockTest {
    @Test
    fun authenticatedCipherCreatesAndReopensDraftAndDownloadKeys() {
        val context = RuntimeEnvironment.getApplication()
        for (draft in listOf(true, false)) {
            val name = if (draft) "auth-bound-drafts" else "auth-bound-downloads"
            val root = File(context.filesDir, name)
            val wrapping = SecretKeySpec(ByteArray(32) { 12 }, "AES")
            var operation: AuthBoundCipherSpi? = null
            val store = PhoneOfflineUnlockStore(context, root, name, draft = draft, newCipher = {
                AuthBoundCipherSpi().also { operation = it }.let(::AuthBoundCipher)
            }) { wrapping }

            val denied = store.prepare()
            val failure = assertThrows(IllegalBlockSizeException::class.java) { store.finish(denied, denied.operation, 0) }
            assertEquals("authentication required", failure.message)
            assertFalse(store.hasWrappedKey())

            val creation = store.prepare()
            requireNotNull(operation).authenticated = true // BiometricPrompt authorized this operation.
            val created = store.finish(creation, creation.operation, 0)
            val key = requireNotNull(created.key(1))
            if (draft) {
                val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)), "session", "agent", "project")
                assertEquals(PhoneDraftSave.SAVED, PhoneDraftStore(root).save(PhoneDraft(source, "saved", emptyList()), key) { true })
            }
            created.lock()
            val reopen = store.prepare()
            requireNotNull(operation).authenticated = true
            val restored = requireNotNull(store.finish(reopen, reopen.operation, 2).key(3))
            assertTrue(key.encoded.contentEquals(restored.encoded))
            if (draft) assertEquals("saved", PhoneDraftStore(root).list(restored).drafts.single().text)
        }
    }

    @Test
    fun existingWrappedKeysAndDraftsRemainReadable() {
        val context = RuntimeEnvironment.getApplication()
        for (draft in listOf(true, false)) {
            val name = if (draft) "existing-draft-key" else "existing-download-key"
            val root = File(context.filesDir, name)
            val material = ByteArray(32) { 13 }
            val key = SecretKeySpec(material, "AES")
            val wrapping = SecretKeySpec(ByteArray(32) { 14 }, "AES")
            val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)), "session", "agent", "project")
            if (draft) {
                assertEquals(PhoneDraftSave.SAVED, PhoneDraftStore(root).save(PhoneDraft(source, "existing", emptyList()), key) { true })
            }
            // Create the pre-fix on-disk format using its original AAD and key order.
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, wrapping)
            val aad = if (draft) "louiselm-offline-draft-key-v1" else "louiselm-offline-download-key-v1"
            cipher.updateAAD(aad.toByteArray(Charsets.UTF_8))
            val wrapped = cipher.iv + cipher.doFinal(material)
            assertTrue(context.getSharedPreferences(name, Context.MODE_PRIVATE).edit()
                .putString("wrapped", Base64.encodeToString(wrapped, Base64.NO_WRAP)).commit())

            val store = PhoneOfflineUnlockStore(context, root, name, draft = draft) { wrapping }
            val prepared = store.prepare()
            val restored = requireNotNull(store.finish(prepared, prepared.operation, 0).key(1))
            assertTrue(material.contentEquals(restored.encoded))
            if (draft) assertEquals("existing", PhoneDraftStore(root).list(restored).drafts.single().text)
        }
    }

    @Test
    fun localDeadlinesRequireInteractionAndAreIndependentOfOnlineAuthority() {
        val period = PhoneOfflinePeriod(ByteArray(32) { 1 }, 1_000)
        assertNotNull(period.key(300_999))
        assertNull(period.key(301_000))
        assertNull(period.key(1_001))
        val active = PhoneOfflinePeriod(ByteArray(32) { 2 }, 0)
        repeat(13) { assertTrue(active.confirmInteraction(it * 299_999L)) }
        assertNotNull(active.key(3_599_999))
        assertFalse(active.confirmInteraction(3_600_000))
        assertNull(active.key(1))
        val locked = PhoneOfflinePeriod(ByteArray(32) { 3 }, 0)
        locked.lock()
        assertNull(locked.key(1))
    }

    @Test
    fun wrappedDownloadKeyCanBeUnlockedOfflineAndWrongKeysDoNotResetIt() {
        val context = RuntimeEnvironment.getApplication()
        val wrapping = SecretKeySpec(ByteArray(32) { 4 }, "AES")
        val wrong = SecretKeySpec(ByteArray(32) { 5 }, "AES")
        val directory = File(context.filesDir, "offline-key-test")
        val store = PhoneOfflineUnlockStore(context, directory) { wrapping }
        val creation = store.prepare()
        val created = store.finish(creation, creation.operation, 0)
        val original = requireNotNull(created.key(1)).encoded
        created.lock()
        val broken = PhoneOfflineUnlockStore(context, directory) { wrong }
        val failed = broken.prepare()
        assertThrows(GeneralSecurityException::class.java) { broken.finish(failed, failed.operation, 0) }
        val retry = store.prepare()
        assertTrue(original.contentEquals(requireNotNull(store.finish(retry, retry.operation, 2).key(3)).encoded))
    }

    @Test
    fun cancellationDoesNotCreateAUsableUnlock() {
        val context = RuntimeEnvironment.getApplication()
        val wrapping = SecretKeySpec(ByteArray(32) { 8 }, "AES")
        val store = PhoneOfflineUnlockStore(context, File(context.filesDir, "offline-cancel-test"), "offline-cancel-test") { wrapping }
        val prepared = store.prepare()
        prepared.discard()
        assertThrows(IllegalStateException::class.java) { store.finish(prepared, prepared.operation, 0) }
        assertEquals(false, store.hasWrappedKey())
    }
    @Test
    fun draftKeyIsIndependentOfDownloadKey() {
        val context = RuntimeEnvironment.getApplication()
        val downloads = PhoneOfflineUnlockStore(context, File(context.filesDir, "separate-downloads"), "separate-downloads") {
            SecretKeySpec(ByteArray(32) { 4 }, "AES")
        }
        val drafts = PhoneOfflineUnlockStore(context, File(context.filesDir, "separate-drafts"), "separate-drafts", draft = true) {
            SecretKeySpec(ByteArray(32) { 5 }, "AES")
        }
        val download = downloads.prepare().let { downloads.finish(it, it.operation, 0).key(1)!!.encoded }
        val draft = drafts.prepare().let { drafts.finish(it, it.operation, 0).key(1)!!.encoded }
        assertFalse(download.contentEquals(draft))
        assertTrue(downloads.hasWrappedKey())
        assertTrue(drafts.hasWrappedKey())
        val reopen = drafts.prepare()
        assertTrue(draft.contentEquals(drafts.finish(reopen, reopen.operation, 2).key(3)!!.encoded))
    }

    @Test
    fun provenDraftKeyLossRequiresExplicitResetAndFencesOldKeys() {
        val context = RuntimeEnvironment.getApplication()
        val root = File(context.filesDir, "draft-loss-test")
        val wrapping = SecretKeySpec(ByteArray(32) { 9 }, "AES")
        val original = PhoneOfflineUnlockStore(context, root, "draft-loss-test", draft = true) { wrapping }
        val created = original.prepare()
        val oldKey = requireNotNull(original.finish(created, created.operation, 0).key(1))
        val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)), "session", "agent", "project")
        val store = PhoneDraftStore(root)
        assertEquals(PhoneDraftSave.SAVED, store.save(PhoneDraft(source, "unrecoverable", emptyList()), oldKey) { true })
        var removed = false
        val lost = PhoneOfflineUnlockStore(context, root, "draft-loss-test", draft = true,
            removeWrappingKey = { removed = true }) { throw KeyPermanentlyInvalidatedException() }
        assertThrows(IllegalStateException::class.java) { lost.resetLostDraftKey() }
        assertThrows(KeyPermanentlyInvalidatedException::class.java) { lost.prepare() }
        assertTrue(store.list(oldKey).drafts.isNotEmpty())
        lost.resetLostDraftKey()
        assertTrue(removed)
        assertFalse(lost.hasWrappedKey())
        assertEquals(PhoneDraftSave.DAMAGED, store.save(PhoneDraft(source, "late stale edit", emptyList()), oldKey) { true })
        assertTrue(store.list(oldKey).drafts.isEmpty())
        val replacement = original.prepare()
        val newKey = requireNotNull(original.finish(replacement, replacement.operation, 2).key(3))
        assertEquals(PhoneDraftSave.SAVED, store.save(PhoneDraft(source, "new work", emptyList()), newKey) { true })
    }

    @Test
    fun temporaryDraftKeyFailurePreservesDataForRetry() {
        val context = RuntimeEnvironment.getApplication()
        val root = File(context.filesDir, "draft-retry-test")
        val wrapping = SecretKeySpec(ByteArray(32) { 6 }, "AES")
        val store = PhoneOfflineUnlockStore(context, root, "draft-retry-test", draft = true) { wrapping }
        val prepared = store.prepare()
        val original = requireNotNull(store.finish(prepared, prepared.operation, 0).key(1)).encoded
        val temporary = PhoneOfflineUnlockStore(context, root, "draft-retry-test", draft = true) {
            throw GeneralSecurityException("temporary")
        }
        assertThrows(GeneralSecurityException::class.java) { temporary.prepare() }
        assertFalse(temporary.hasProvenDraftKeyLoss())
        assertThrows(IllegalStateException::class.java) { temporary.resetLostDraftKey() }
        val retry = store.prepare()
        assertTrue(original.contentEquals(requireNotNull(store.finish(retry, retry.operation, 2).key(3)).encoded))
    }

}

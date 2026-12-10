package dev.louiselm.capture

import android.app.KeyguardManager
import android.content.Context
import android.os.PowerManager
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.util.Base64
import java.io.File
import java.security.GeneralSecurityException
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.SecretKeySpec
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** Populate an exact old or current persisted wrapper with a software key in isolated test storage. */
internal fun seedWrappedLocalKey(context: Context, name: String, draft: Boolean, material: SecretKey,
    wrapper: SecretKey, legacy: Boolean) {
    val version = if (legacy) 1 else 2
    val type = if (draft) "draft" else "download"
    val cipher = Cipher.getInstance("AES/GCM/NoPadding")
    cipher.init(Cipher.ENCRYPT_MODE, wrapper)
    cipher.updateAAD("louiselm-offline-$type-key-v$version".toByteArray(Charsets.UTF_8))
    val encoded = Base64.encodeToString(cipher.iv + cipher.doFinal(material.encoded), Base64.NO_WRAP)
    assertTrue(context.getSharedPreferences(name, Context.MODE_PRIVATE).edit().remove("wrapped").remove("wrapped-v2")
        .putString(if (legacy) "wrapped" else "wrapped-v2", encoded).commit())
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class PhoneLocalKeysTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private val wrapper = SecretKeySpec(ByteArray(32) { 9 }, "AES")
    private val source = PhoneOfflineSource("aa".repeat(32), PhoneControlTarget("11".repeat(16), "22".repeat(16)), "session", "agent", "project")
    private val work = PhoneDraft(source, "saved work", emptyList())

    @Before
    fun unlocked() {
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
    }

    @Test @Config(sdk = [30, 34, 35, 37])
    fun wrappingKeysRequireAnUnlockedDeviceButNoAdditionalAuthentication() {
        val spec = phoneLocalWrappingKeySpec("local-key-test")
        assertTrue(spec.isUnlockedDeviceRequired)
        assertFalse(spec.isUserAuthenticationRequired)
        assertEquals(256, spec.keySize)
    }

    @Test
    fun silentLocalKeysAreIndependentAndReopenTheSameDataAfterRestart() {
        val draftRoot = File(app.filesDir, "drafts")
        val downloadStore = PhoneLocalKeyStore(app, File(app.filesDir, "downloads"), "downloads") { wrapper }
        val draftStore = PhoneLocalKeyStore(app, draftRoot, "drafts", draft = true) { wrapper }
        val downloaded = downloadStore.open()
        val drafts = draftStore.open()
        val downloadedSecret = requireNotNull(downloaded.key())
        val draftSecret = requireNotNull(drafts.key())
        assertNotEquals(downloadedSecret, draftSecret)
        assertEquals(PhoneDraftSave.SAVED, PhoneDraftStore(draftRoot).save(work, draftSecret) { true })
        downloaded.close()
        drafts.close()
        assertNull(drafts.key())
        val reopenedDownloads = downloadStore.open()
        val reopenedDrafts = draftStore.open()
        assertArrayEquals(downloadedSecret.encoded, requireNotNull(reopenedDownloads.key()).encoded)
        assertArrayEquals(draftSecret.encoded, requireNotNull(reopenedDrafts.key()).encoded)
        assertEquals(work, PhoneDraftStore(draftRoot).list(requireNotNull(reopenedDrafts.key())).drafts.single())
        reopenedDownloads.close()
        reopenedDrafts.close()
    }

    @Test
    fun deviceLockRefusesLocalAccessWithoutDeletingOrRecreatingAKey() {
        val root = File(app.filesDir, "locked")
        val store = PhoneLocalKeyStore(app, root, "locked", draft = true) { wrapper }
        val key = store.open()
        val original = requireNotNull(key.key())
        assertEquals(PhoneDraftSave.SAVED, PhoneDraftStore(root).save(work, original) { true })
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(true)
        assertNull(key.key())
        assertThrows(GeneralSecurityException::class.java) { store.open() }
        assertFalse(store.hasProvenDraftKeyLoss())
        assertThrows(IllegalStateException::class.java) {
            shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
            store.resetLostDraftKey()
        }
        key.close()
        val reopened = store.open()
        assertArrayEquals(original.encoded, requireNotNull(reopened.key()).encoded)
        assertEquals(work, PhoneDraftStore(root).list(requireNotNull(reopened.key())).drafts.single())
        reopened.close()
    }

    @Test
    fun wrongOrTemporarilyUnavailableWrappingKeyCannotResetDrafts() {
        val root = File(app.filesDir, "draft-retry")
        val original = PhoneLocalKeyStore(app, root, "draft-retry", draft = true) { wrapper }
        val key = original.open()
        val secret = requireNotNull(key.key())
        assertEquals(PhoneDraftSave.SAVED, PhoneDraftStore(root).save(work, secret) { true })
        key.close()
        val wrong = PhoneLocalKeyStore(app, root, "draft-retry", draft = true) { SecretKeySpec(ByteArray(32) { 3 }, "AES") }
        val temporary = PhoneLocalKeyStore(app, root, "draft-retry", draft = true) { throw GeneralSecurityException("temporary") }
        for (store in listOf(wrong, temporary)) {
            assertThrows(GeneralSecurityException::class.java) { store.open() }
            assertFalse(store.hasProvenDraftKeyLoss())
            assertThrows(IllegalStateException::class.java) { store.resetLostDraftKey() }
        }
        val retry = original.open()
        assertEquals(work, PhoneDraftStore(root).list(requireNotNull(retry.key())).drafts.single())
        retry.close()
    }

    @Test
    fun provenPermanentLossFencesTheRetiredKeyOnlyAfterConfirmation() {
        val root = File(app.filesDir, "draft-loss")
        val original = PhoneLocalKeyStore(app, root, "draft-loss", draft = true) { wrapper }
        val opened = original.open()
        val oldKey = requireNotNull(opened.key())
        val drafts = PhoneDraftStore(root)
        assertEquals(PhoneDraftSave.SAVED, drafts.save(work, oldKey) { true })
        opened.close()
        var removed = false
        val lost = PhoneLocalKeyStore(app, root, "draft-loss", draft = true, removeWrappingKey = { removed = true }) {
            throw KeyPermanentlyInvalidatedException()
        }
        assertThrows(IllegalStateException::class.java) { lost.resetLostDraftKey() }
        assertThrows(KeyPermanentlyInvalidatedException::class.java) { lost.open() }
        assertTrue(lost.hasProvenDraftKeyLoss())
        assertEquals(work, drafts.list(oldKey).drafts.single())
        lost.resetLostDraftKey()
        assertTrue(removed)
        assertFalse(lost.hasProvenDraftKeyLoss())
        assertEquals(PhoneDraftSave.DAMAGED, drafts.save(work.copy(text = "late stale edit"), oldKey) { true })
        assertTrue(drafts.list(oldKey).drafts.isEmpty())
        val replacement = original.open()
        assertEquals(PhoneDraftSave.SAVED, drafts.save(work.copy(text = "new work"), requireNotNull(replacement.key())) { true })
        replacement.close()
    }

    @Test
    fun missingWrappedRecordAloneDoesNotProvePermanentKeyLoss() {
        val root = File(app.filesDir, "missing-wrap")
        val key = SecretKeySpec(ByteArray(32) { 4 }, "AES")
        val drafts = PhoneDraftStore(root)
        assertEquals(PhoneDraftSave.SAVED, drafts.save(work, key) { true })
        val store = PhoneLocalKeyStore(app, root, "missing-wrap", draft = true) {
            throw AssertionError("Must not generate a replacement while unreadable drafts exist")
        }
        assertThrows(GeneralSecurityException::class.java) { store.open() }
        assertFalse(store.hasProvenDraftKeyLoss())
        assertThrows(IllegalStateException::class.java) { store.resetLostDraftKey() }
        assertEquals(work, drafts.list(key).drafts.single())
    }

    @Test
    fun oldDownloadsAreDroppedWithoutClearingReceiverOrSourceFences() {
        val root = File(app.filesDir, "legacy-downloads")
        val downloads = PhoneOfflineStore(root)
        val page = PhoneControlReply.SessionPage(source.target.controllerId, source.target.subjectId, "33".repeat(16), 1, "ready",
            listOf(PhoneControlEntry.Message(1, "assistant", "legacy text", false)), 0, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
        val legacyKey = SecretKeySpec(ByteArray(32) { 3 }, "AES")
        assertEquals(PhoneOfflineSave.SAVED, downloads.save(source, sequenceOf(page), true, 1, 1, 1_000_000, legacyKey) { true })
        val denied = source.copy(target = PhoneControlTarget(source.target.controllerId, "44".repeat(16)))
        downloads.denySource(denied)
        val fence = downloads.sourceFence(denied)
        val revoked = "bb".repeat(32)
        downloads.markRevoked(revoked)
        seedWrappedLocalKey(app, "legacy-downloads", false, legacyKey, wrapper, legacy = true)

        val local = PhoneLocalKeyStore(app, root, "legacy-downloads") { wrapper }.open()
        val key = requireNotNull(local.key())
        assertTrue(downloads.listAll(key).copies.isEmpty())
        assertTrue(root.walkTopDown().none { it.name.endsWith(".meta") || it.name.endsWith(".data") })
        assertEquals(fence, downloads.sourceFence(denied))
        assertThrows(SecurityException::class.java) { downloads.sourceFence(source.copy(receiver = revoked)) }
        assertEquals(PhoneOfflineSave.SAVED, downloads.save(source, sequenceOf(page), false, 2, 2, 1_000_000, key) { true })
        assertEquals(page, downloads.readPage(source, 0, key))
        local.close()
    }
}

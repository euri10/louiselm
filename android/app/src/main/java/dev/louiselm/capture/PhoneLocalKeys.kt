package dev.louiselm.capture

import android.annotation.SuppressLint
import android.app.KeyguardManager
import android.content.Context
import android.os.PowerManager
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.channels.OverlappingFileLockException
import java.nio.file.Files
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.security.KeyStoreException
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

internal fun phoneLocalDeviceUsable(context: Context): Boolean =
    context.getSystemService(PowerManager::class.java).isInteractive &&
        !context.getSystemService(KeyguardManager::class.java).isDeviceLocked

/** Process-local data key. Its lifetime is the device/Activity lock, not online authority or a timer. */
internal class PhoneLocalKey(context: Context, material: ByteArray) {
    private val app = context.applicationContext
    private var material: ByteArray? = material.copyOf()

    init { require(material.size == 32) }

    fun isAvailable(): Boolean = phoneLocalDeviceUsable(app) && synchronized(this) { material != null }

    fun key(): SecretKey? = if (phoneLocalDeviceUsable(app)) synchronized(this) {
        material?.let { SecretKeySpec(it, "AES") }
    } else null

    /**
     * Finish sealing typed work at the lock boundary using only the already-open material.
     * This does no I/O, returns only ciphertext, cannot reopen the key, and always closes it.
     * It also works if Android has already reported the device locked at broadcast delivery.
     */
    @Synchronized
    fun sealDraftsAndClose(store: PhoneDraftStore, drafts: List<PhoneDraft>): List<PhoneSealedDraft?> {
        try {
            val key = material?.let { SecretKeySpec(it, "AES") } ?: return List(drafts.size) { null }
            return drafts.map { draft ->
                when (val sealed = offlineResult { PhoneControlResult.Value(store.sealDraft(draft, key)) }) {
                    is PhoneControlResult.Value -> sealed.value
                    is PhoneControlResult.Failure -> null
                }
            }
        } finally {
            close()
        }
    }

    @Synchronized
    fun close() {
        material?.fill(0)
        material = null
    }
}

/** Unwrap a download or draft key silently while the device is unlocked. Call off the main thread. */
internal class PhoneLocalKeyStore(
    context: Context,
    private val root: File,
    preferencesName: String = "phone-offline-key-v1",
    private val draft: Boolean = false,
    private val removeWrappingKey: () -> Unit = ::removePhoneDraftWrappingKey,
    private val wrappingKey: (Boolean) -> SecretKey = if (draft) ::phoneDraftWrappingKey else ::phoneOfflineWrappingKey,
) {
    private val app = context.applicationContext
    private val preferences = app.getSharedPreferences(preferencesName, Context.MODE_PRIVATE)
    private data class WrappedKeys(val current: String?, val legacy: String?)
    @Volatile private var lostKey: WrappedKeys? = null

    private fun wrappedKeys() = WrappedKeys(preferences.getString(WRAPPED, null), preferences.getString(LEGACY_WRAPPED, null))

    @SuppressLint("UseKtx") // The Boolean is the durability result, not a best-effort preference edit.
    fun open(): PhoneLocalKey = withKeyLock {
        if (!phoneLocalDeviceUsable(app)) throw GeneralSecurityException("device is locked")
        val keys = wrappedKeys()
        lostKey = null
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        var material: ByteArray? = null
        try {
            if (keys.current == null) {
                // M2: never try the old per-operation key or silently overwrite unreadable drafts.
                val existing = hasRecords()
                if (existing && keys.legacy == null) throw KeyStoreException("local key is missing")
                if (draft && existing) throw PhoneDraftKeyLost()
                cipher.init(Cipher.ENCRYPT_MODE, wrappingKey(true))
                cipher.updateAAD(if (draft) DRAFT_AAD else DOWNLOAD_AAD)
                material = ByteArray(32).also { SecureRandom().nextBytes(it) }
                val wrapped = cipher.iv + cipher.doFinal(material)
                if (wrapped.size != WRAPPED_BYTES) throw GeneralSecurityException("invalid wrapped local key")
                if (!phoneLocalDeviceUsable(app)) throw GeneralSecurityException("device is locked")
                if (draft) PhoneDraftStore(root).installKey(SecretKeySpec(material, "AES"))
                else if (existing) PhoneOfflineStore(root).dropLegacyCopies()
                if (!preferences.edit().putString(WRAPPED, Base64.encodeToString(wrapped, Base64.NO_WRAP))
                        .remove(LEGACY_WRAPPED).commit()) throw IOException("local key could not be stored")
            } else {
                val wrapped = try { Base64.decode(keys.current, Base64.NO_WRAP) } catch (error: IllegalArgumentException) {
                    throw GeneralSecurityException("local key is unreadable", error)
                }
                if (wrapped.size != WRAPPED_BYTES) throw GeneralSecurityException("local key is unreadable")
                cipher.init(Cipher.DECRYPT_MODE, wrappingKey(false), GCMParameterSpec(128, wrapped, 0, NONCE_BYTES))
                cipher.updateAAD(if (draft) DRAFT_AAD else DOWNLOAD_AAD)
                material = cipher.doFinal(wrapped, NONCE_BYTES, wrapped.size - NONCE_BYTES)
            }
            if (material.size != 32) throw GeneralSecurityException("invalid local key")
            if (!phoneLocalDeviceUsable(app)) throw GeneralSecurityException("device is locked")
            PhoneLocalKey(app, material)
        } catch (error: KeyPermanentlyInvalidatedException) {
            if (draft) lostKey = keys
            throw error
        } catch (error: PhoneDraftKeyLost) {
            if (draft) lostKey = keys
            throw error
        } finally {
            material?.fill(0)
        }
    }

    fun hasProvenDraftKeyLoss(): Boolean = lostKey != null

    /** Called only after a permanent loss was shown and the operator confirmed deletion. */
    @SuppressLint("UseKtx") // Reset must not claim success unless the preference removal is durable.
    fun resetLostDraftKey() = withKeyLock {
        if (!phoneLocalDeviceUsable(app)) throw GeneralSecurityException("device is locked")
        val expected = lostKey ?: throw IllegalStateException("draft key loss has not been proved")
        if (!draft || wrappedKeys() != expected) throw IOException("draft key changed")
        PhoneDraftStore(root).resetLost()
        removeWrappingKey()
        if (!preferences.edit().remove(WRAPPED).remove(LEGACY_WRAPPED).commit()) throw IOException("draft key reset failed")
        lostKey = null
    }

    private fun <T> withKeyLock(block: () -> T): T {
        // Publication/reset acquire the data store's lock inside this key lock; data
        // store operations never acquire the wrapping-key lock.
        if (Files.isSymbolicLink(root.toPath())) throw IOException("invalid local data path")
        if (!root.isDirectory && !root.mkdirs() && !root.isDirectory) throw IOException("local data unavailable")
        val lockFile = File(root, ".key-lock")
        if (Files.isSymbolicLink(lockFile.toPath())) throw IOException("invalid local key lock")
        return FileOutputStream(lockFile, true).channel.use { channel ->
            val lock = try { channel.tryLock() } catch (_: OverlappingFileLockException) { null }
                ?: throw IOException("local key is busy")
            lock.use { block() }
        }
    }

    private fun hasRecords(): Boolean {
        val entries = root.listFiles() ?: throw IOException("local data unavailable")
        // A crash may leave every live file in the rollback directory.
        if (entries.any { it.name == ".restoring" }) return true
        if (draft) return entries.any { it.name.endsWith(".draft") }
        return entries.filter { it.name.matches(Regex("[0-9a-f]{64}")) }.any { directory ->
            if (Files.isSymbolicLink(directory.toPath()) || !directory.isDirectory) throw IOException("invalid download path")
            val files = directory.listFiles() ?: throw IOException("downloads unavailable")
            files.any { it.name.endsWith(".meta") || it.name.endsWith(".data") }
        }
    }

    private companion object {
        const val WRAPPED = "wrapped-v2"
        const val LEGACY_WRAPPED = "wrapped"
        const val NONCE_BYTES = 12
        const val WRAPPED_BYTES = NONCE_BYTES + 32 + 16
        val DOWNLOAD_AAD = "louiselm-offline-download-key-v2".toByteArray(Charsets.UTF_8)
        val DRAFT_AAD = "louiselm-offline-draft-key-v2".toByteArray(Charsets.UTF_8)
    }
}

private fun phoneOfflineWrappingKey(create: Boolean): SecretKey = phoneLocalWrappingKey(OFFLINE_KEY_ALIAS, create)
private fun phoneDraftWrappingKey(create: Boolean): SecretKey = phoneLocalWrappingKey(DRAFT_KEY_ALIAS, create)

private fun phoneLocalWrappingKey(alias: String, create: Boolean): SecretKey {
    val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    (store.getKey(alias, null) as? SecretKey)?.let { return it }
    if (!create) {
        if (alias == DRAFT_KEY_ALIAS) throw PhoneDraftKeyLost()
        throw KeyStoreException("download wrapping key is missing")
    }
    return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
        init(phoneLocalWrappingKeySpec(alias))
        generateKey()
    }
}

internal fun phoneLocalWrappingKeySpec(alias: String): KeyGenParameterSpec =
    KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
        .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
        .setKeySize(256).setUnlockedDeviceRequired(true).build()

private const val OFFLINE_KEY_ALIAS = "louiselm-offline-download-wrap-v2"
private const val DRAFT_KEY_ALIAS = "louiselm-offline-draft-wrap-v2"

private class PhoneDraftKeyLost : KeyStoreException("draft wrapping key is permanently missing or retired")

private fun removePhoneDraftWrappingKey() {
    KeyStore.getInstance("AndroidKeyStore").apply { load(null); deleteEntry(DRAFT_KEY_ALIAS) }
}

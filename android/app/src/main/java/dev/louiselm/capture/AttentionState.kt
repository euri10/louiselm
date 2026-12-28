package dev.louiselm.capture

import android.annotation.SuppressLint
import android.content.Context
import android.content.SharedPreferences
import org.json.JSONObject
import java.io.IOException
import java.util.UUID

/** Firebase Installations uses 22 URL-safe base64 characters; reject tokens and malformed IDs. */
internal fun validAttentionInstallation(fid: String): Boolean =
    fid.length == 22 && fid.all { it in 'A'..'Z' || it in 'a'..'z' || it in '0'..'9' || it == '_' || it == '-' }

/** Exact authenticated receiver wire body; no callback metadata or Session content. */
internal fun attentionInstallationBody(fid: String): ByteArray {
    require(validAttentionInstallation(fid)) { "invalid notification installation ID" }
    return JSONObject().put("fid", fid).toString().toByteArray(Charsets.UTF_8)
}

/** App-private, pairing-scoped push state. Call on a background thread.
 * Shared preferences serialize short state transitions; no network or presentation runs under its lock.
 * A failed durable write throws IOException and must not be acknowledged as delivered.
 */
internal class AttentionState(
    context: Context,
    private val binding: () -> String? = PairingStore(context)::binding,
) {
    private val app = context.applicationContext
    private val preferences = app.getSharedPreferences("attention-push", Context.MODE_PRIVATE)

    private fun currentBinding(): String? {
        val current = binding() ?: return null
        if (preferences.getString("owner", null) != current) {
            val enabled = preferences.getBoolean("enabled", false)
            persist(preferences.edit().clear().putString("owner", current).putBoolean("enabled", enabled))
        }
        return current
    }

    private fun enabled() = preferences.getBoolean("enabled", false) && !preferences.getBoolean("blocked", false)

    fun owner(): String? = synchronized(preferences) {
        currentBinding()?.takeIf { enabled() }
    }

    fun enable(): Boolean = synchronized(preferences) {
        if (binding() == null) return false
        owner()
        // Revocation requires repairing the pairing, not repeatedly enabling the old credential.
        if (preferences.getBoolean("blocked", false)) return false
        persist(preferences.edit().putBoolean("enabled", true).remove("unconfigured"))
        true
    }

    fun block(expected: String): Boolean {
        synchronized(preferences) {
            if (currentBinding() != expected) return false
            persist(preferences.edit().putBoolean("blocked", true))
        }
        cancelObsoleteNotifications(app)
        return true
    }

    fun installationPrepared(expected: String): Boolean = update(expected) { putBoolean("installation_prepared", true) }
    fun needsInstallationReset(expected: String): Boolean = synchronized(preferences) {
        owner() == expected && !preferences.getBoolean("installation_prepared", false)
    }

    fun registered(expected: String): Boolean = update(expected) {
        putBoolean("installation_registered", true).remove("unconfigured")
    }

    /** The laptop has no push settings, so this phone cannot be registered now. */
    fun unconfigured(expected: String): Boolean = update(expected) {
        putBoolean("unconfigured", true).remove("installation_registered")
    }
    fun isUnconfigured(expected: String): Boolean = synchronized(preferences) {
        owner() == expected && preferences.getBoolean("unconfigured", false)
    }
    fun readyOwner(): String? = synchronized(preferences) {
        owner()?.takeIf { preferences.getBoolean("installation_registered", false) }
    }

    /** A random local installation marker prevents an old intent following a new pairing. */
    fun notificationNonce(expected: String): String? {
        val nonce = synchronized(preferences) {
            if (readyOwner() != expected) return@synchronized null
            preferences.getString("nonce", null)
                ?: UUID.randomUUID().toString().also { persist(preferences.edit().putString("nonce", it)) }
        }
        if (nonce == null && readyOwner() == null) cancelObsoleteNotifications(app)
        return nonce
    }

    /** Observation must never rotate a nonce or clean up another pairing's alerts. */
    fun registeredNonce(expected: String): String? = synchronized(preferences) {
        if (binding() != expected || preferences.getString("owner", null) != expected ||
            !enabled() || !preferences.getBoolean("installation_registered", false)) return null
        preferences.getString("nonce", null)?.takeIf(::validCanonicalUuid)
    }

    /** Work replacement or process death must leave the latest unexpanded wake recoverable. */
    fun pendingWake(expected: String): Long? = synchronized(preferences) {
        if (readyOwner() != expected) return null
        preferences.getLong("notified", 0).takeIf { it > preferences.getLong("expanded", 0) }
    }

    fun expandedThrough(expected: String): Long = synchronized(preferences) {
        if (readyOwner() != expected) return Long.MAX_VALUE
        preferences.getLong("expanded", 0)
    }

    fun expanded(expected: String, generation: Long): Boolean = synchronized(preferences) {
        if (readyOwner() != expected || generation > preferences.getLong("notified", 0)) return false
        persist(preferences.edit().putLong("expanded", maxOf(generation, preferences.getLong("expanded", 0))))
        true
    }

    fun deliver(expected: String, generation: Long, show: () -> Boolean): Boolean {
        val previous: Long
        synchronized(preferences) {
            if (owner() != expected || generation <= 0) return false
            previous = preferences.getLong("notified", 0)
            if (generation <= previous) return false
            persist(preferences.edit().putLong("notified", generation))
        }
        // Reserve first to reject concurrent duplicates, but never call Android presentation under a lock.
        val delivered = owner() == expected && show()
        if (!delivered) synchronized(preferences) {
            if (owner() == expected && preferences.getLong("notified", 0) == generation) {
                persist(preferences.edit().putLong("notified", previous))
            }
        }
        return delivered
    }

    private fun update(expected: String, change: SharedPreferences.Editor.() -> Unit): Boolean = synchronized(preferences) {
        if (owner() != expected) return false
        persist(preferences.edit().apply(change))
        true
    }

    @SuppressLint("UseKtx") // Durable generation and ownership transitions require the commit Boolean.
    private fun persist(editor: SharedPreferences.Editor) {
        if (!editor.commit()) throw IOException("notification state could not be persisted")
    }
}

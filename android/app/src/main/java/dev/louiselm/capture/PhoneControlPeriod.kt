package dev.louiselm.capture

import java.security.PrivateKey
import java.security.Signature

/** Process-only authority from one enrolled key; the read and Act owners have independent lifetimes. */
internal class PhoneControlPeriod(
    val grant: PhoneControlGrant,
    val periodId: String,
    privateKey: PrivateKey,
    private val startedAtMs: Long,
    val sendSupported: Boolean? = null,
    val readOnly: Boolean = false,
) {
    private var key: PrivateKey? = privateKey
    private val absoluteDeadline = startedAtMs + 3_600_000L
    private var idleDeadline = startedAtMs + 300_000L

    @Synchronized
    fun isActive(nowMs: Long): Boolean {
        if (nowMs < startedAtMs || nowMs >= idleDeadline || nowMs >= absoluteDeadline) key = null
        return key != null
    }

    @Synchronized
    fun remainingMs(nowMs: Long): Long =
        if (isActive(nowMs)) minOf(idleDeadline, absoluteDeadline) - nowMs else 0

    /** Call only after an actual user interaction was accepted, never for background traffic. */
    @Synchronized
    fun confirmInteraction(nowMs: Long, startedMs: Long = nowMs): Boolean {
        if (!isActive(nowMs) || startedMs < startedAtMs || startedMs > nowMs) return false
        idleDeadline = maxOf(idleDeadline, minOf(startedMs + 300_000L, absoluteDeadline))
        return true
    }

    /** Returns no signature after lock or expiry, or for a different grant, receiver or period. */
    @Synchronized
    fun sign(request: PhoneControlRequest, nowMs: Long): ByteArray? {
        if (!isActive(nowMs) || request.grantId != grant.grantId || request.grantRevision != grant.revision ||
            request.receiverIdentity != grant.receiverIdentity || request.periodId != periodId) return null
        if (!readOnly && request.action == 89) return null
        if (readOnly && request.action !in setOf(1, 2, 12, 89, 90) && request.action !in 48..50 &&
            request.action !in 81..85) return null
        val current = key ?: return null
        return Signature.getInstance("SHA256withECDSA").run {
            initSign(current)
            update(request.transcript())
            sign()
        }
    }

    @Synchronized
    fun lock() {
        key = null
    }
}

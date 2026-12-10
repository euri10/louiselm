package dev.louiselm.capture

import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import java.util.concurrent.atomic.AtomicLong

/** Process-owned Act key, independent of any Activity or read lease. Main-thread state;
 * the generation and the period's signing/expiry checks also fence background work. */
internal class PhoneActState {
    private val generation = AtomicLong()
    private val handler = Handler(Looper.getMainLooper())
    private val expiry = Runnable { scheduleExpiry() }
    private var period: PhoneControlPeriod? = null

    fun current(): PhoneControlPeriod? = period?.takeIf { it.isActive(SystemClock.elapsedRealtime()) }

    fun begin(): Long = generation.incrementAndGet()

    fun active(token: Long): Boolean = generation.get() == token

    fun install(token: Long, opened: PhoneControlPeriod): Boolean {
        if (!active(token) || opened.readOnly || !opened.isActive(SystemClock.elapsedRealtime())) return false
        period?.lock()
        period = opened
        scheduleExpiry()
        return true
    }

    /** Invalidate pending proofs before discarding the key, returning only its exact end identity. */
    fun lock(): PhoneControlPeriod? {
        generation.incrementAndGet()
        handler.removeCallbacks(expiry)
        val ended = period
        period = null
        ended?.lock()
        return ended
    }

    fun scheduleExpiry() {
        handler.removeCallbacks(expiry)
        val remaining = period?.remainingMs(SystemClock.elapsedRealtime()) ?: return
        if (remaining == 0L) period = null
        else handler.postDelayed(expiry, remaining)
    }
}

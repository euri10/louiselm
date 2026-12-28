package dev.louiselm.capture

import android.app.Application

/** Owns recorder and draft reservations and Act authority for the app process. */
class CaptureApplication : Application() {
    internal val voiceRecordingLocks = mutableSetOf<String>()
    internal val voiceMetadataLock = Any()
    internal val phoneAct = PhoneActState()
    private val activeDrafts = mutableSetOf<String>()

    override fun onCreate() {
        super.onCreate()
        startSavedFirebase(this)
    }

    /**
     * Reserve editor IDs across the gap between retaining a copy, reserving its action
     * and separating or rolling it back. A competing removal fails without waiting.
     * Only the IDs survive across I/O. Never hold the monitor while calling the operation.
     */
    internal fun <T> withDrafts(ids: Collection<String>, operation: () -> PhoneControlResult<T>): PhoneControlResult<T> {
        synchronized(activeDrafts) {
            if (ids.any { it in activeDrafts }) return PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            activeDrafts.addAll(ids)
        }
        return try {
            operation()
        } finally {
            synchronized(activeDrafts) { for (id in ids) activeDrafts.remove(id) }
        }
    }
}

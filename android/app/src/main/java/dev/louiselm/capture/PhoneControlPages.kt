package dev.louiselm.capture

internal data class PhoneSessionRefresh(val page: PhoneControlReply.SessionPage, val missingOlder: Boolean)

internal fun PhoneHistorySource.merge(other: PhoneHistorySource): PhoneHistorySource? {
    if (replay != other.replay || archive != other.archive) return null
    return copy(redaction = if (redaction == "present" || other.redaction == "present") "present" else "unknown",
        missing = missing || other.missing, truncated = truncated || other.truncated)
}

/** Rebuild the visible range from one revision; the caller owns the bounded network reads. */
internal fun reconcilePhoneSessionPages(
    newest: PhoneControlReply.SessionPage,
    previous: PhoneControlReply.SessionPage?,
    window: Int,
    readOlder: (Long, Long, Int) -> PhoneControlResult<PhoneControlReply.SessionPage>,
    readFresh: () -> PhoneControlResult<PhoneControlReply.SessionPage>,
): PhoneControlResult<PhoneSessionRefresh> {
    val oldest = previous?.entries?.firstOrNull()?.seq ?: return PhoneControlResult.Value(PhoneSessionRefresh(newest, false))
    if (previous.revision == newest.revision) {
        if (previous.status != newest.status || previous.settings != newest.settings || previous.currentPermission != newest.currentPermission || previous.currentInteractions != newest.currentInteractions || previous.queue != newest.queue || previous.stopTurnId != newest.stopTurnId) return PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED)
        return PhoneControlResult.Value(PhoneSessionRefresh(newest, false))
    }
    return rebuildPhoneSessionRange(newest, oldest, window, readOlder, readFresh)
}

/** Re-read a previous visible range using only its oldest sequence, never a retained page. */
internal fun rebuildPhoneSessionRange(
    newest: PhoneControlReply.SessionPage,
    oldest: Long?,
    window: Int,
    readOlder: (Long, Long, Int) -> PhoneControlResult<PhoneControlReply.SessionPage>,
    readFresh: () -> PhoneControlResult<PhoneControlReply.SessionPage>,
): PhoneControlResult<PhoneSessionRefresh> {
    if (oldest == null) return PhoneControlResult.Value(PhoneSessionRefresh(newest, false))
    var entries = newest.entries
    var cursor = newest.nextBefore
    var complete = newest.complete
    var source = newest.source
    var reads = 0
    val maxReads = (window + 49) / 50
    while ((entries.firstOrNull()?.seq ?: Long.MAX_VALUE) > oldest && cursor != 0L && entries.size < window && reads < maxReads) {
        reads++
        when (val result = readOlder(cursor, newest.revision, minOf(50, window - entries.size))) {
            is PhoneControlResult.Failure -> {
                if (result.outcome != PhoneControlOutcome.STALE_SUBJECT) return result
                return when (val fresh = readFresh()) {
                    is PhoneControlResult.Failure -> fresh
                    is PhoneControlResult.Value -> PhoneControlResult.Value(PhoneSessionRefresh(fresh.value, true))
                }
            }
            is PhoneControlResult.Value -> {
                val older = result.value
                if (older.controllerId != newest.controllerId || older.subjectId != newest.subjectId ||
                    older.revision != newest.revision || older.status != newest.status || older.settings != newest.settings || older.currentPermission != newest.currentPermission || older.currentInteractions != newest.currentInteractions || older.queue != newest.queue || older.stopTurnId != newest.stopTurnId ||
                    older.entries.any { it.seq >= cursor } || (older.nextBefore != 0L && older.nextBefore >= cursor) ||
                    (older.entries.isNotEmpty() && entries.isNotEmpty() && older.entries.last().seq >= entries.first().seq)) {
                    return PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED)
                }
                entries = older.entries + entries
                cursor = older.nextBefore
                complete = complete && older.complete
                source = source.merge(older.source) ?: return PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED)
            }
        }
    }
    val missing = (entries.firstOrNull()?.seq ?: Long.MAX_VALUE) > oldest
    return PhoneControlResult.Value(PhoneSessionRefresh(newest.copy(entries = entries, nextBefore = cursor, complete = complete, source = source), missing))
}

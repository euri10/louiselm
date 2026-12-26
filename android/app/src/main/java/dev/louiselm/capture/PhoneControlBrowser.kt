package dev.louiselm.capture

import android.os.SystemClock

internal enum class SessionPriority { ERROR, PERMISSION, UNREAD, WARNING, WORKING, IDLE }

internal data class PhoneSessionRow(val target: PhoneControlTarget, val summary: PhoneControlSessionSummary, val operateSessions: Boolean = false) {
    val priority: SessionPriority get() = sessionPriority(summary.status, summary.failure, summary.unreadTurnId)
}

internal fun sessionPriority(status: String, failure: String?, unreadTurnId: String?): SessionPriority = when {
    status == "error" || failure == "error" || failure == "usage_limit" -> SessionPriority.ERROR
    status == "waiting_permission" -> SessionPriority.PERMISSION
    unreadTurnId != null -> SessionPriority.UNREAD
    failure == "warning" || status == "cancelling" || status == "disposing" -> SessionPriority.WARNING
    status != "ready" -> SessionPriority.WORKING
    else -> SessionPriority.IDLE
}

internal enum class PhoneListState { CURRENT, UNCHECKED, STOPPED, STALE, OFFLINE }

internal data class PhoneSessionList(
    val state: PhoneListState,
    val rows: List<PhoneSessionRow> = emptyList(),
    val controllers: List<String> = emptyList(),
    val hiddenCount: Int? = null,
)

/**
 * One scan on the screen's serial worker. The period fixes receiver and grant for
 * every request. Strict wire ordering makes (controller, subject) unique within it.
 * A null batch result yields to the screen without exposing intermediate rows.
 */
internal class PhoneControlBrowser(
    private val client: PhoneControlClient,
    private val period: PhoneControlPeriod,
    private var interaction: Boolean,
) {
    private class Attempt {
        var roster: PhoneControlReply.ControllerList? = null
        val controllers = mutableListOf<String>()
        var afterController: String? = null
        var afterSubject: String? = null
        val lists = mutableListOf<PhoneControlReply.SessionList>()
        val rows = mutableListOf<PhoneSessionRow>()
        var verified = 0
    }

    private var attempt = Attempt()
    private var restarts = 0

    fun batch(maySend: () -> Boolean): PhoneControlResult<PhoneSessionList?> {
        repeat(10) {
            if (!maySend()) return state(PhoneListState.STALE)
            val scan = attempt
            val result = when {
                scan.roster == null || scan.afterController != null -> roster(scan, maySend)
                scan.lists.size < scan.controllers.size || scan.afterSubject != null -> sessions(scan, maySend)
                scan.verified < scan.controllers.size -> verify(scan, maySend)
                else -> roster(scan, maySend)
            }
            interaction = false
            when (result) {
                is PhoneControlResult.Value -> if (result.value != null) return result
                is PhoneControlResult.Failure -> when {
                    result.outcome == PhoneControlOutcome.STALE_SUBJECT && restarts++ < 2 -> attempt = Attempt()
                    result.transportFailure -> return state(PhoneListState.OFFLINE)
                    result.outcome in setOf(PhoneControlOutcome.MALFORMED, PhoneControlOutcome.UNAVAILABLE,
                        PhoneControlOutcome.UNSUPPORTED, PhoneControlOutcome.STALE_SUBJECT) -> return state(PhoneListState.STALE)
                    else -> return result
                }
            }
        }
        return PhoneControlResult.Value(null)
    }

    private fun state(state: PhoneListState) = PhoneControlResult.Value(PhoneSessionList(state))
    private fun changed() = PhoneControlResult.Failure(PhoneControlOutcome.STALE_SUBJECT)

    private fun roster(scan: Attempt, maySend: () -> Boolean): PhoneControlResult<PhoneSessionList?> {
        val result = client.listControllers(period, SystemClock.elapsedRealtime(), after = scan.afterController,
            interaction = interaction, maySend = maySend)
        if (result is PhoneControlResult.Failure) return result
        val page = (result as PhoneControlResult.Value).value
        val first = scan.roster
        if (first != null && (first.rosterStamp != page.rosterStamp || first.editorState != page.editorState)) return changed()
        if (page.editorState == PhoneEditorState.UNKNOWN) return state(PhoneListState.STALE)
        if (first != null && scan.afterController == null) {
            if (first.controllers != page.controllers || first.nextAfter != page.nextAfter) return changed()
            if (page.editorState == PhoneEditorState.STOPPED) return state(PhoneListState.STOPPED)
            val state = if (scan.lists.any { it.unchecked }) PhoneListState.UNCHECKED else PhoneListState.CURRENT
            // lists holds one verified first page per editor, regardless of continuations.
            val hidden = scan.lists.sumOf { it.hiddenCount.toLong() }
            if (hidden > Int.MAX_VALUE) return state(PhoneListState.STALE)
            return PhoneControlResult.Value(PhoneSessionList(state, scan.rows.sortedBy { it.priority },
                scan.controllers.toList(), hidden.toInt()))
        }
        if (first == null) scan.roster = page
        scan.controllers.addAll(page.controllers)
        scan.afterController = page.nextAfter.ifEmpty { null }
        return PhoneControlResult.Value(null)
    }

    private fun sessions(scan: Attempt, maySend: () -> Boolean): PhoneControlResult<PhoneSessionList?> {
        val index = if (scan.afterSubject == null) scan.lists.size else scan.lists.lastIndex
        val controller = scan.controllers[index]
        val result = client.listSessions(period, SystemClock.elapsedRealtime(), controller,
            after = scan.afterSubject, maySend = maySend)
        if (result is PhoneControlResult.Failure) return result
        val page = (result as PhoneControlResult.Value).value
        if (scan.afterSubject == null) scan.lists.add(page)
        else {
            val first = scan.lists[index]
            if (first.listRevision != page.listRevision || first.unchecked != page.unchecked ||
                first.operateSessions != page.operateSessions || first.hiddenCount != page.hiddenCount || page.sessions.isEmpty()) return changed()
        }
        for (row in page.sessions) scan.rows.add(PhoneSessionRow(PhoneControlTarget(controller, row.subjectId), row, page.operateSessions))
        scan.afterSubject = page.nextAfter.ifEmpty { null }
        return PhoneControlResult.Value(null)
    }

    private fun verify(scan: Attempt, maySend: () -> Boolean): PhoneControlResult<PhoneSessionList?> {
        val first = scan.lists[scan.verified]
        val result = client.listSessions(period, SystemClock.elapsedRealtime(), first.controllerId, maySend = maySend)
        if (result is PhoneControlResult.Failure) return result
        val page = (result as PhoneControlResult.Value).value
        if (first.copy(operationId = page.operationId) != page) return changed()
        scan.verified++
        return PhoneControlResult.Value(null)
    }
}

package dev.louiselm.capture

import android.app.AlertDialog
import android.content.Context
import android.os.SystemClock
import android.text.InputType
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import java.io.IOException
import java.text.DateFormat
import java.util.Date
import java.util.Locale

private const val PIN_REFRESH_INTERVAL_MS = 10_000L
private const val MEBIBYTE = 1024L * 1024

internal enum class PhonePinWarning(val message: Int?) {
    CLEAR(null),
    INCOMPLETE(R.string.phone_offline_incomplete),
    UNAVAILABLE(R.string.phone_offline_failed),
}

/** Owns downloaded-copy browsing, retention controls, local key and periodic pin refresh for one Activity. */
internal class PhoneOfflineCopies(private val activity: PhoneControlActivity) {
    private val authority get() = activity.authority
    private val composer get() = activity.composer
    private val sessionScreen get() = activity.sessionScreen
    private val voice get() = activity.voice

    private lateinit var offlineOlderButton: Button
    private lateinit var offlineNewerButton: Button
    private lateinit var offlineUnpinButton: Button
    private lateinit var offlineRemoveButton: Button
    private lateinit var pinWarningView: TextView
    private var displayedPinWarning = PhonePinWarning.CLEAR
    var offlineKey: PhoneLocalKey? = null
        private set
    var visibleOfflinePage: PhoneControlReply.SessionPage? = null
        private set
    var showingOffline = false
    var selectedOffline: PhoneOfflineCopy? = null
        private set
    private var offlinePageIndex = 0
    private var removingCopy = false
    private data class LockedCopy(val identity: Pair<String, PhoneControlTarget>?, val index: Int)
    private var lockedCopy: LockedCopy? = null
    val awaitingUnlock: Boolean get() = lockedCopy != null
    private var pinRefreshIndex = 0
    private val pinRefresh = Runnable { refreshPinnedCopy() }

    fun installOfflineKey(key: PhoneLocalKey, warning: PhonePinWarning) {
        offlineKey = key
        updatePinWarning(warning)
    }

    fun clearSelectedCopy() {
        selectedOffline = null
    }

    fun closeOfflineKey() {
        offlineKey?.close()
        offlineKey = null
        updatePinWarning(PhonePinWarning.CLEAR)
    }

    fun clearOfflinePage() {
        selectedOffline = null
        visibleOfflinePage = null
    }

    fun rememberForUnlock() {
        if (!showingOffline || lockedCopy != null) return
        lockedCopy = LockedCopy(selectedOffline?.source?.let { it.receiver to it.target }, offlinePageIndex)
    }

    fun forgetUnlockPosition() {
        lockedCopy = null
    }

    fun restoreAfterUnlock() {
        if (lockedCopy == null) return
        if (!activity.foreground || !activity.deviceUsable() || activity.busy || offlineKey?.isAvailable() != true) return
        activity.saved.show(restoring = true)
    }

    fun addPinWarning(add: (View) -> Unit) {
        pinWarningView = TextView(activity).apply { textSize = 16f; visibility = View.GONE }
        add(pinWarningView)
    }

    // Automatic recent-page copies may be partial by design. The workspace
    // warning tracks kept copies; individual copy views report their own state.
    private fun pinWarning(listing: PhoneOfflineListing): PhonePinWarning = when {
        listing.damaged.isNotEmpty() -> PhonePinWarning.UNAVAILABLE
        listing.copies.any { it.pinned && (it.incomplete || it.refreshFailed) } -> PhonePinWarning.INCOMPLETE
        else -> PhonePinWarning.CLEAR
    }

    /** Load the persisted warning alongside the local key, off the main thread. */
    fun readPinWarning(local: PhoneLocalKey): PhonePinWarning = when (val result = offlineResult {
        val key = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
        PhoneControlResult.Value(pinWarning(activity.offlineStore.listAll(key)))
    }) {
        is PhoneControlResult.Value -> result.value
        is PhoneControlResult.Failure -> PhonePinWarning.UNAVAILABLE
    }

    private fun canPublishPinWarning(local: PhoneLocalKey): Boolean =
        activity.foreground && !activity.isDestroyed && !activity.isFinishing && activity.deviceUsable() &&
            offlineKey === local && local.isAvailable()

    private fun updatePinWarning(warning: PhonePinWarning) {
        if (displayedPinWarning == warning) return
        displayedPinWarning = warning
        pinWarningView.text = warning.message?.let(activity::getString).orEmpty()
        renderPinWarning()
    }

    private fun renderPinWarning() {
        // The open copy explains its own gaps. Keep independent workspace errors visible.
        val copy = selectedOffline
        val covered = showingOffline && displayedPinWarning == PhonePinWarning.INCOMPLETE &&
            copy != null && copy.pinned && (copy.incomplete || copy.refreshFailed)
        pinWarningView.visibility = if (displayedPinWarning.message == null || covered) View.GONE else View.VISIBLE
    }

    fun addKeepControl(menu: LinearLayout) {
        menu.addView(Button(activity).apply {
            tag = R.string.phone_offline_keep
            menuRow(R.drawable.ic_saved)
            text = activity.getString(R.string.phone_offline_keep)
            setOnClickListener { activity.withNetwork { keepOffline() } }
        })
        renderKeepControl(offlineKey?.isAvailable() == true)
    }

    private fun renderKeepControl(available: Boolean) {
        val button = activity.sessionMenu.findViewWithTag<Button>(R.string.phone_offline_keep) ?: return
        button.visibility = if (available) View.VISIBLE else View.GONE
        button.isEnabled = !activity.busy
    }

    fun addOfflineControls(add: (View) -> Unit) {
        offlineOlderButton = Button(activity).apply {
            text = activity.getString(R.string.phone_offline_next)
            setOnClickListener { openOfflinePage(offlinePageIndex + 1, false) }
        }
        add(offlineOlderButton)
        offlineNewerButton = Button(activity).apply {
            text = activity.getString(R.string.phone_offline_previous)
            setOnClickListener { openOfflinePage(offlinePageIndex - 1, false) }
        }
        add(offlineNewerButton)
        offlineUnpinButton = Button(activity).apply {
            text = activity.getString(R.string.phone_offline_unpin)
            setOnClickListener { selectedOffline?.let(::toggle) }
        }
        add(offlineUnpinButton)
        offlineRemoveButton = Button(activity).apply {
            text = activity.getString(R.string.phone_offline_remove)
            setOnClickListener {
                if (!activity.busy) selectedOffline?.let {
                    removingCopy = true
                    activity.saved.deleteCopies(listOf(it))
                }
            }
        }
        add(offlineRemoveButton)
    }

    fun renderOfflineControls(unlocked: Boolean, offlineAvailable: Boolean) {
        renderPinWarning()
        renderKeepControl(unlocked && offlineAvailable && sessionScreen.sessionPage != null && !showingOffline)
        offlineOlderButton.visibility = if (offlineAvailable && showingOffline && selectedOffline != null &&
            offlinePageIndex + 1 < (selectedOffline?.pages ?: 0)) View.VISIBLE else View.GONE
        offlineOlderButton.isEnabled = !activity.busy
        offlineNewerButton.visibility = if (offlineAvailable && showingOffline && selectedOffline != null && offlinePageIndex > 0) View.VISIBLE else View.GONE
        offlineNewerButton.isEnabled = !activity.busy
        offlineUnpinButton.visibility = if (offlineAvailable && showingOffline && selectedOffline?.pinned == true) View.VISIBLE else View.GONE
        offlineUnpinButton.isEnabled = !activity.busy
        offlineRemoveButton.visibility = if (offlineAvailable && showingOffline && selectedOffline != null) View.VISIBLE else View.GONE
        offlineRemoveButton.removalLabel(activity.busy && removingCopy, R.string.phone_offline_remove)
        offlineRemoveButton.isEnabled = !activity.busy
    }

    /** Restore only the recorded identity and page after reloading the unlocked store. */
    fun restoreCopy(listing: PhoneOfflineListing): Boolean {
        val restore = lockedCopy ?: return false
        val copy = listing.copies.firstOrNull { it.source.receiver to it.source.target == restore.identity }
        if (copy == null) {
            forgetUnlockPosition()
            return false
        }
        openCopy(copy, restore)
        return true
    }

    private fun openCopy(copy: PhoneOfflineCopy, restore: LockedCopy? = null) {
        if (offlineKey?.isAvailable() != true) return
        activity.conversation.pad(0, 0)
        voice.stopVoicePlayback()
        composer.closeDraftList()
        showingOffline = true
        selectedOffline = copy
        removingCopy = false
        offlinePageIndex = restore?.index?.coerceIn(0, copy.pages - 1) ?: 0
        activity.conversation.removeAllViews()
        openOfflinePage(offlinePageIndex, restore == null, restore)
    }

    fun updateListing(listing: PhoneOfflineListing) = updatePinWarning(pinWarning(listing))

    fun openSaved(copy: PhoneOfflineCopy) = openCopy(copy)

    fun addDamaged(listing: PhoneOfflineListing) {
        for (id in listing.damaged.distinct()) {
            activity.conversation.addView(Button(activity).apply {
                text = activity.getString(R.string.phone_offline_remove_damaged, id.take(12))
                setOnClickListener { if (isShown && composer.showingSaved && !activity.busy && activity.deviceUsable()) confirmRemoveDamaged(id, this) }
            })
        }
    }

    private fun confirmRemoveDamaged(id: String, button: Button) {
        val dialog = AlertDialog.Builder(activity).setTitle(R.string.phone_offline_remove_damaged_title)
            .setMessage(R.string.phone_offline_remove_damaged_warning)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_offline_remove) { _, _ ->
                val current = offlineKey ?: return@setPositiveButton
                if (activity.busy || !activity.foreground || !button.isShown || !current.isAvailable()) return@setPositiveButton
                button.accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
                button.setText(R.string.saved_removing)
                button.isEnabled = false
                authority.task({ mayContinue -> offlineResult {
                    val key = current.key()
                        ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                    if (!activity.foreground || !mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    activity.offlineStore.removeDamaged(id, key)
                    PhoneControlResult.Value(Unit)
                } }, { activity.saved.removalFailed() }, local = true) { _, _ ->
                    activity.busy = false
                    if (activity.foreground && offlineKey === current) activity.saved.show(afterRemoval = true)
                }
            }.create()
        activity.showSecureDialog(dialog)
    }

    private fun openOfflinePage(index: Int, markOpened: Boolean, restore: LockedCopy? = null) {
        val current = offlineKey ?: return
        val copy = selectedOffline ?: return
        if (index !in 0 until copy.pages) return
        authority.task({ mayContinue -> offlineResult {
            val key = current.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            if (!activity.foreground || !mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            val page = activity.offlineStore.readPage(copy.source, index, key)
            if (!activity.foreground || !mayContinue() || !current.isAvailable()) {
                return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            }
            val opened = if (markOpened) System.currentTimeMillis() else copy.openedAtMs
            if (markOpened) activity.offlineStore.markOpened(copy.source, opened, key)
            PhoneControlResult.Value(page to copy.copy(openedAtMs = maxOf(copy.openedAtMs, opened)))
        } }, { if (activity.foreground) activity.render(R.string.phone_offline_failed) }) { (page, opened), _ ->
            activity.busy = false
            if (!activity.foreground || offlineKey !== current || !current.isAvailable()) return@task
            selectedOffline = opened
            offlinePageIndex = index
            visibleOfflinePage = page
            activity.render()
            displayOfflinePage(copy, page)
            if (restore != null && lockedCopy === restore) {
                forgetUnlockPosition()
                activity.restoreScrollAfterLayout()
            }
        }
    }

    fun displayOfflinePage(copy: PhoneOfflineCopy, page: PhoneControlReply.SessionPage) {
        // A cursor on the last stored page means the download stopped early.
        sessionScreen.displayPage(page, olderNotSaved = offlinePageIndex + 1 == copy.pages && page.nextBefore != 0L)
        activity.conversation.addView(TextView(activity).apply { text = activity.getString(R.string.phone_offline_stale) }, 0)
        activity.conversation.addView(TextView(activity).apply {
            text = activity.getString(R.string.phone_offline_source, copy.source.name, copy.source.agent, copy.source.project,
                copy.source.receiver, copy.source.target.controllerId, copy.source.target.subjectId,
                DateFormat.getDateTimeInstance().format(Date(copy.refreshedAtMs)))
        }, 1)
        if (copy.refreshFailed) activity.conversation.addView(TextView(activity).apply { setText(R.string.phone_offline_refresh_failed) }, 2)
        activity.conversation.addView(TextView(activity).apply { text = activity.getString(R.string.phone_offline_copy_notice) })
        activity.conversation.visibility = View.VISIBLE
    }

    fun toggle(copy: PhoneOfflineCopy) {
        val current = offlineKey ?: return
        authority.task({ mayContinue -> offlineResult {
            val key = current.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            if (!activity.foreground || !mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            activity.offlineStore.setPinned(copy.source, !copy.pinned, key)
            PhoneControlResult.Value(Unit)
        } }, { if (activity.foreground) activity.render(R.string.phone_offline_failed) }) { _, _ ->
            activity.busy = false
            if (activity.foreground && offlineKey === current) activity.saved.show()
        }
    }

    fun offlineBudget(): Long {
        val budget = activity.getSharedPreferences("phone-offline-settings-v1", Context.MODE_PRIVATE)
            .getLong("budget", PHONE_OFFLINE_DEFAULT_BUDGET)
        require(budget > 0)
        return budget
    }

    fun changeOfflineBudget() {
        val input = EditText(activity).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            setText(String.format(Locale.ROOT, "%d", offlineBudget() / MEBIBYTE))
        }
        val dialog = AlertDialog.Builder(activity).setTitle(R.string.phone_offline_budget_title).setView(input)
            .setNegativeButton(android.R.string.cancel, null)
            .setPositiveButton(R.string.phone_offline_budget_apply) { _, _ ->
                val amount = input.text.toString().toLongOrNull()
                if (amount == null || amount <= 0 || amount > Long.MAX_VALUE / MEBIBYTE) {
                    activity.render(R.string.phone_offline_budget_invalid)
                    activity.setup.budgetChanged(R.string.phone_offline_budget_invalid)
                } else saveOfflineBudget(amount * MEBIBYTE)
            }.create()
        activity.showSecureDialog(dialog)
    }

    @android.annotation.SuppressLint("UseKtx") // A confirmed limit must be durably stored before it is reported.
    private fun saveOfflineBudget(budget: Long) {
        val current = offlineKey ?: return
        authority.task({ mayContinue -> offlineResult {
            val key = current.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
            if (!activity.foreground || !mayContinue()) return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
            val result = activity.offlineStore.maintainAll(budget, System.currentTimeMillis(), key)
            if (result == PhoneOfflineSave.SAVED &&
                !activity.getSharedPreferences("phone-offline-settings-v1", Context.MODE_PRIVATE).edit().putLong("budget", budget).commit()) {
                throw IOException("offline limit could not be stored")
            }
            PhoneControlResult.Value(result)
        } }, {
            if (activity.foreground) {
                activity.render(R.string.phone_offline_failed)
                activity.setup.budgetChanged(R.string.phone_offline_failed)
            }
        }) { result, _ ->
            activity.busy = false
            activity.render(offlineSaveMessage(result))
            activity.setup.budgetChanged(offlineSaveMessage(result))
        }
    }

    fun offlineSaveMessage(result: PhoneOfflineSave): Int? = when (result) {
        PhoneOfflineSave.SAVED -> null
        PhoneOfflineSave.BYTE_LIMIT -> R.string.phone_offline_full
        PhoneOfflineSave.SESSION_LIMIT -> R.string.phone_offline_count
        PhoneOfflineSave.DAMAGED, PhoneOfflineSave.CANCELLED -> R.string.phone_offline_failed
        PhoneOfflineSave.KEEP_EXISTING -> R.string.phone_offline_incomplete
        PhoneOfflineSave.REVOKED -> R.string.phone_revoked
    }

    private fun keepOffline() {
        val online = authority.period ?: return
        val local = offlineKey ?: return
        val requested = sessionScreen.target ?: return
        val source = sessionScreen.selectedSource?.takeIf { it.target == requested && it.receiver == online.grant.receiverIdentity }
            ?: PhoneOfflineSource(online.grant.receiverIdentity, requested, activity.getString(R.string.phone_open_session), "", "")
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        authority.task({ mayContinue ->
            val result = offlineResult {
                val key = local.key() ?: return@offlineResult PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED)
                downloadPhoneOffline(activity.offlineStore, source, key, offlineBudget(), System.currentTimeMillis(), true,
                    { activity.foreground && mayContinue() && pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) &&
                        local.isAvailable() },
                    { count -> activity.runOnUiThread {
                        if (activity.foreground && mayContinue() && local.isAvailable()) {
                            activity.statusView.text = activity.resources.getQuantityString(R.plurals.phone_offline_progress, count, count)
                        }
                    } },
                ) { cursor, revision, interaction ->
                    activity.client.readSession(online, requested, SystemClock.elapsedRealtime(), before = cursor, limit = 50,
                        expectedRevision = revision, interaction = interaction) {
                        activity.foreground && mayContinue() && pairing.binding() == binding && online.isActive(SystemClock.elapsedRealtime()) &&
                            local.isAvailable()
                    }
                }
            }
            if (activity.foreground && local.isAvailable()) {
                val warning = readPinWarning(local)
                activity.runOnUiThread {
                    if (canPublishPinWarning(local)) updatePinWarning(warning)
                }
            }
            result
        }, { outcome -> if (activity.foreground) activity.showFailure(outcome) }) { result, _ ->
            activity.busy = false
            if (!activity.foreground || offlineKey !== local || authority.period !== online) return@task
            val message = when {
                result.save != PhoneOfflineSave.SAVED -> offlineSaveMessage(result.save)
                result.interruption != null -> R.string.phone_offline_partial
                else -> R.string.phone_offline_saved
            }
            activity.render(message.takeUnless { it == displayedPinWarning.message })
        }
    }

    fun cancelPinRefresh() {
        activity.handler.removeCallbacks(pinRefresh)
    }

    fun schedulePinRefresh() {
        activity.handler.removeCallbacks(pinRefresh)
        val now = SystemClock.elapsedRealtime()
        if (activity.foreground && authority.period?.isActive(now) == true && offlineKey?.isAvailable() == true) {
            activity.handler.postDelayed(pinRefresh, PIN_REFRESH_INTERVAL_MS)
        }
    }

    /** Refresh one pin per tick without renewing online authority or its actual-open timestamp. */
    private fun refreshPinnedCopy() {
        val online = authority.period ?: return
        val local = offlineKey ?: return
        if (!activity.foreground || activity.busy || !hasReceiverNetworkAccess(activity)) {
            schedulePinRefresh()
            return
        }
        val pairing = PairingStore(activity.applicationContext)
        val binding = pairing.binding() ?: return
        val token = activity.generation.get()
        val index = pinRefreshIndex
        pinRefreshIndex = (pinRefreshIndex + 1) % PHONE_OFFLINE_SESSION_LIMIT
        activity.networkExecutor.execute {
            val result = offlineResult {
                val key = local.key() ?: return@offlineResult PhoneControlResult.Value(null)
                val mayContinue = {
                    activity.foreground && activity.active(token) && pairing.binding() == binding &&
                        online.isActive(SystemClock.elapsedRealtime()) && local.isAvailable()
                }
                if (!mayContinue()) return@offlineResult PhoneControlResult.Value(null)
                val listing = activity.offlineStore.listAll(key)
                val pins = listing.copies.filter { it.pinned && it.source.receiver == online.grant.receiverIdentity }
                if (pins.isEmpty()) return@offlineResult PhoneControlResult.Value(pinWarning(listing))
                val copy = pins[index % pins.size]
                // The downloader records failure on a retained pin, and replaces its
                // metadata on success. Cancellation or revocation need not leave a pin.
                // Read the resulting saved state, not the outcome of this one attempt.
                downloadPhoneOffline(activity.offlineStore, copy.source, key, offlineBudget(), System.currentTimeMillis(),
                    false, mayContinue, {}) { cursor, revision, interaction ->
                    activity.client.readSession(online, copy.source.target, SystemClock.elapsedRealtime(), before = cursor,
                        expectedRevision = revision, interaction = interaction, maySend = mayContinue)
                }
                if (!activity.foreground || !local.isAvailable()) return@offlineResult PhoneControlResult.Value(null)
                PhoneControlResult.Value(pinWarning(activity.offlineStore.listAll(key)))
            }
            activity.runOnUiThread {
                if (canPublishPinWarning(local) && authority.period === online) {
                    when (result) {
                        is PhoneControlResult.Value -> result.value?.let(::updatePinWarning)
                        is PhoneControlResult.Failure -> if (activity.active(token)) updatePinWarning(PhonePinWarning.UNAVAILABLE)
                    }
                    schedulePinRefresh()
                }
            }
        }
    }
}

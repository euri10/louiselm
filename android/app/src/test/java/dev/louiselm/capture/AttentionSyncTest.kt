package dev.louiselm.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 37])
class AttentionSyncTest {
    @Test
    fun lateRegistrationAndFetchCannotPublishIntoReplacementPairing() {
        var binding = "register-old"
        val state = AttentionState(RuntimeEnvironment.getApplication()) { binding }
        state.enable()
        syncAttention(state, binding, { "old-token" }, {
            binding = "register-new"
            UploadAttempt.Success
        }, { error("obsolete fetch after late registration") }) { _, _ -> error("obsolete publication") }
        assertNull(state.readyOwner())
        state.deliver(binding, 9) { true }
        syncAttention(state, binding, { "new-token" }, { UploadAttempt.Success }, {
            binding = "fetch-new"
            PhoneControlResult.Value(listOf(WakeReference(9, "ab".repeat(16))))
        }) { _, _ -> error("obsolete publication") }
        assertFalse(RuntimeEnvironment.getApplication().getSharedPreferences("attention-push",
            android.content.Context.MODE_PRIVATE).contains("snapshot"))
        assertNull(state.readyOwner())
    }

    @Test
    fun offlineFetchRetriesWithoutRotatingAgainAndPublishesOnlyExactReferences() {
        val state = AttentionState(RuntimeEnvironment.getApplication()) { "pair" }
        state.enable()
        val rotations = mutableListOf<Boolean>()
        var attempts = 0
        assertTrue(state.deliver("pair", 8) { true })
        val rows = listOf(WakeReference(8, "ab".repeat(16)))
        fun sync() = syncAttention(state, "pair", { reset -> rotations += reset; "current-token" }, {
            assertEquals("current-token", it)
            UploadAttempt.Success
        }, {
            attempts++
            assertEquals(8L, it)
            if (attempts == 1) PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE) else PhoneControlResult.Value(rows)
        }) { generation, refs ->
            assertEquals(rows, refs)
            state.expanded("pair", generation)
        }
        assertTrue(sync() is UploadAttempt.Retry)
        assertEquals("pair", state.readyOwner())
        assertEquals(UploadAttempt.Success, sync())
        assertEquals(listOf(true, false), rotations)
        assertFalse(RuntimeEnvironment.getApplication().getSharedPreferences("attention-push",
            android.content.Context.MODE_PRIVATE).contains("snapshot"))
        assertNull(state.pendingWake("pair"))
        assertEquals(8L, state.expandedThrough("pair"))
    }

    @Test
    fun replacementDuringTokenLookupCannotRegisterOrFetchWithOldWork() {
        var binding = "old"
        val state = AttentionState(RuntimeEnvironment.getApplication()) { binding }
        state.enable()
        assertEquals(UploadAttempt.Success, syncAttention(state, "old", {
            binding = "new"
            "obsolete-token"
        }, { error("obsolete registration") }, { error("obsolete fetch") }) { _, _ -> error("obsolete publication") })
        assertNull(state.readyOwner())
        assertTrue(state.needsInstallationReset("new"))
    }

    @Test
    fun revokedRegistrationBlocksRepeatedCallbacksAndNeverFetches() {
        val state = AttentionState(RuntimeEnvironment.getApplication()) { "pair" }
        state.enable()
        assertTrue(syncAttention(state, "pair", { "token" }, {
            UploadAttempt.OperatorAction("revoked")
        }, { error("revoked fetch") }) { _, _ -> error("revoked publication") } is UploadAttempt.OperatorAction)
        assertNull(state.owner())
        assertEquals(UploadAttempt.Success, syncAttention(state, "pair", {
            error("revoked token lookup")
        }, { error("revoked registration") }, { error("revoked fetch") }) { _, _ -> error("revoked publication") })
    }
}

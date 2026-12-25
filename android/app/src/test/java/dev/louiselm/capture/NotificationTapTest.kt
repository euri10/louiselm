package dev.louiselm.capture

import android.Manifest
import android.app.NotificationManager
import android.content.Context
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 34])
class NotificationTapTest {
    @Test
    fun coalescedWakesReplaceOnlyTheirOwnPendingAlertsAndKeepImmutableRoutes() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        app.getSharedPreferences("pairing-v2", Context.MODE_PRIVATE).edit().putString("ciphertext", "fixture").commit()
        val state = AttentionState(app)
        state.enable()
        val owner = requireNotNull(state.owner())
        state.registered(owner)
        val nonce = requireNotNull(state.notificationNonce(owner))
        val manager = app.getSystemService(NotificationManager::class.java)
        val notifications = shadowOf(manager)
        val a = WakeReference(2, "ab".repeat(16))
        val b = WakeReference(4, "cd".repeat(16))
        fun deliver(generation: Long) = state.deliver(owner, generation) {
            showAttentionNotification(app, NotificationTap(nonce, generation))
        }
        assertTrue(deliver(4))
        val pending = notifications.allNotifications.single().contentIntent
        assertEquals(NotificationTap(nonce, 4), notificationTap(shadowOf(pending).savedIntent))
        assertTrue(publishWake(app, state, owner, 4, listOf(a, b)))
        val taps = notifications.allNotifications.map { notification ->
            val intent = shadowOf(notification.contentIntent)
            assertTrue(intent.isImmutable)
            assertNull(intent.savedIntent.extras)
            notificationTap(intent.savedIntent)
        }
        assertEquals(setOf(NotificationTap(nonce, 2, a.reference), NotificationTap(nonce, 4, b.reference)), taps.toSet())
        assertFalse(deliver(2))
        assertFalse(deliver(4))
        assertEquals(2, notifications.size())
        manager.cancelAll()
        assertTrue(publishWake(app, state, owner, 4, listOf(a, b)))
        assertEquals(0, notifications.size())
        assertTrue(deliver(6))
        assertTrue(publishWake(app, state, owner, 6, listOf(a, b, WakeReference(6, a.reference))))
        assertEquals(1, notifications.size())
        assertEquals(NotificationTap(nonce, 6, a.reference),
            notificationTap(shadowOf(notifications.allNotifications.single().contentIntent).savedIntent))
        // The receiver no longer knows this wake. Work may still wait, so its generic alert stays.
        manager.cancelAll()
        assertTrue(deliver(8))
        assertTrue(publishWake(app, state, owner, 8, emptyList()))
        assertEquals(NotificationTap(nonce, 8),
            notificationTap(shadowOf(notifications.allNotifications.single().contentIntent).savedIntent))
        assertNull(state.pendingWake(owner))
        // A known wake without a new event still removes its redundant generic alert.
        manager.cancelAll()
        assertTrue(deliver(10))
        assertTrue(publishWake(app, state, owner, 10, listOf(a)))
        assertEquals(0, notifications.size())
        assertTrue(deliver(12))
        app.getSharedPreferences("pairing-v2", Context.MODE_PRIVATE).edit().putString("ciphertext", "new").commit()
        assertNull(state.notificationNonce(owner))
        assertEquals(0, notifications.size())
    }

    @Test
    fun onlyClosedOrderedOpaqueBatchesForTheRequestedGenerationAreAccepted() {
        val row = """{"generation":2,"reference":"${"ab".repeat(16)}"}"""
        val body = """{"v":1,"generation":4,"references":[$row]}"""
        fun parse(text: String) = parseWakeReferences(text.toByteArray(), 4)
        assertEquals(listOf(WakeReference(2, "ab".repeat(16))), parse(body))
        for (invalid in listOf(
            body.replace(":4", ":5"), body.replace(":2", ":5"), body.replace(":1", ":2"),
            body.replace(row, "$row,$row"), body.replace("ab", "00"), body.replace("ab", "AB"),
            body.replace(row, row.replace("{", """{"name":"private",""")),
            body.replace("{", """{"v":1,"""), body + "{}",
        )) assertNull(parse(invalid))
    }
}

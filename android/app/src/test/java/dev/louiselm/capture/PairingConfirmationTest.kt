package dev.louiselm.capture

import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.TextView
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowAlertDialog

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], qualifiers = "en")
class PairingConfirmationTest {
    private fun views(root: View): Sequence<View> = sequence {
        yield(root)
        if (root is ViewGroup) for (index in 0 until root.childCount) yieldAll(views(root.getChildAt(index)))
    }

    private fun confirm(transition: PairingTransition, vararg presses: String): List<PairingTransition> {
        val confirmed = mutableListOf<PairingTransition>()
        Robolectric.buildActivity(PhoneControlActivity::class.java).setup().use { controller ->
            val activity = controller.get()
            val root = activity.window.decorView
            fun click(label: String) {
                views(root).filterIsInstance<Button>().single { it.isShown && it.text.toString() == label }.performClick()
            }
            shadowOf(activity.getSystemService(android.app.KeyguardManager::class.java)).setIsDeviceLocked(false)
            click(activity.getString(R.string.phone_tools_more))
            click("Settings")
            var cancelled = false
            activity.setup.confirmPairing(transition, 1, "https://laptop.example:7393", confirmed::add) { cancelled = true }
            assertTrue(activity.window.attributes.flags and WindowManager.LayoutParams.FLAG_SECURE != 0)
            assertNull(ShadowAlertDialog.getLatestAlertDialog())
            assertTrue(views(root).filterIsInstance<TextView>().any { it.isShown && it.text == "laptop.example:7393" })
            assertTrue(confirmed.isEmpty())
            for (press in presses) {
                assertTrue(confirmed.isEmpty())
                click(press)
            }
            if (presses.isEmpty()) controller.pause()
            assertEquals(confirmed.isEmpty(), cancelled)
            assertFalse(views(root).filterIsInstance<TextView>().any { it.isShown && it.text == "laptop.example:7393" })
        }
        return confirmed
    }

    @Test
    fun expiredCodesAndUnverifiedLaptopsHaveDistinctSafeRecovery() {
        val payload = org.json.JSONObject().put("v", 2).put("u", "https://laptop.example:7391")
            .put("i", "ab".repeat(32)).put("t", "ab".repeat(32)).put("e", 1L).toString()
        val expired = requireNotNull(runCatching { PairingOffer.parse(payload) }.exceptionOrNull())
        assertEquals(R.string.setup_old_code, pairingFailure(expired, scanning = true))
        assertEquals(R.string.setup_bad_qr, pairingFailure(IllegalArgumentException(), scanning = true))
        val certificate = javax.net.ssl.SSLHandshakeException("fixture").apply {
            initCause(java.security.cert.CertificateException())
        }
        assertEquals(R.string.setup_unverified, pairingFailure(certificate, scanning = false))
        assertEquals(R.string.setup_pair_failed, pairingFailure(java.io.IOException(), scanning = false))
        assertEquals(R.string.receiver_too_old, pairingFailure(UnsupportedReceiver(receiverTooOld = true), scanning = false))
        assertEquals(R.string.app_too_old, pairingFailure(UnsupportedReceiver(receiverTooOld = false), scanning = false))
    }

    @Test
    fun sameReceiverOffersExplicitCredentialRenewalWithoutAutomaticMutation() {
        assertEquals(listOf(PairingTransition.CREDENTIAL_RENEWAL),
            confirm(PairingTransition.ENDPOINT_UPDATE, "Renew pairing", "Renew pairing"))
    }

    @Test
    fun keepPairingSelectsEndpointUpdateInsteadOfReplacingCredential() {
        assertEquals(listOf(PairingTransition.ENDPOINT_UPDATE), confirm(PairingTransition.ENDPOINT_UPDATE, "Update address"))
    }

    @Test
    fun cancelOrDismissDoesNotAuthorizeAnyPairingChange() {
        assertTrue(confirm(PairingTransition.ENDPOINT_UPDATE, "Sessions").isEmpty())
        assertTrue(confirm(PairingTransition.FIRST_PAIR).isEmpty())
    }

    @Test
    fun firstPairAndReceiverMigrationStillRequireTheirOwnConfirmation() {
        assertEquals(listOf(PairingTransition.FIRST_PAIR), confirm(PairingTransition.FIRST_PAIR, "Pair and upload 1 note"))
        assertEquals(listOf(PairingTransition.RECEIVER_MIGRATION), confirm(PairingTransition.RECEIVER_MIGRATION, "Move 1 note"))
    }
}

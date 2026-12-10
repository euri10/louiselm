package dev.louiselm.capture

import android.app.KeyguardManager
import android.os.CancellationSignal
import android.os.Looper
import android.os.PowerManager
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.spec.X509EncodedKeySpec
import java.security.Signature
import java.util.concurrent.ExecutorService
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.util.concurrent.PausedExecutorService
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.annotation.LooperMode
import org.robolectric.util.ReflectionHelpers

@Implements(PairingStore::class, isInAndroidSdk = false)
class SilentReadPairingFixture {
    @Implementation(methodName = "load")
    internal fun load() = PairingConfig("https://example.invalid", "aa".repeat(32), "device", "credential")

    @Implementation
    fun binding() = "fixture-pairing"
}

@Implements(PhoneControlAuthenticator::class, isInAndroidSdk = false)
@Suppress("UNUSED_PARAMETER")
class SilentReadAuthenticatorFixture {
    @Implementation
    fun start(signing: Signature, success: (Signature?) -> Unit, error: (Boolean) -> Unit): CancellationSignal =
        throw AssertionError("BiometricPrompt must not be opened for reading")
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [SilentReadPairingFixture::class, SilentReadAuthenticatorFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
@LooperMode(LooperMode.Mode.PAUSED)
class PhoneReadActivityTest {
    private fun views(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(views(view.getChildAt(index)))
    }

    @Test
    fun unlockedPhoneReadsSessionListAndConversationWithoutAuthenticating() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        val config = requireNotNull(PairingStore(app).load())
        val act = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey() = publicKey()
            override fun publicKey() = phoneControlPublicKey(act.public)
            override fun signingOperation(): Signature = throw AssertionError("Act key must not be used to read")
        }
        val grant = PhoneControlGrant("11".repeat(16), 1, config.receiverIdentitySha256, phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(app).saveGrant(grant)
        val controllerId = "ab".repeat(16)
        val subjectId = "cd".repeat(16)
        val periodId = "22".repeat(16)
        val requests = mutableListOf<Int>()
        val client = PhoneControlClient(app, keys) { _, path, body, maySend ->
            assertTrue(Looper.myLooper() != Looper.getMainLooper())
            assertTrue(maySend())
            when (path) {
                "challenge" -> PhoneControlReply.Challenge(grant.grantId, grant.revision, grant.receiverIdentity,
                    "33".repeat(16), "44".repeat(32), 1000)
                "unlock" -> {
                    val proof = body.getJSONObject("proof")
                    assertEquals(grant.readKeyHash, proof.getString("enrolled_key_hash"))
                    val signed = PhoneControlProof(proof.getString("grant_id"), proof.getLong("grant_revision"),
                        proof.getString("enrolled_key_hash"), proof.getString("receiver_identity"),
                        proof.getString("challenge_id"), proof.getString("challenge"), proof.getString("working_key"))
                    val publicKey = KeyFactory.getInstance("EC").generatePublic(
                        X509EncodedKeySpec(phoneControlHex(phoneControlFixtureKey("read").getString("spki"))))
                    assertTrue(Signature.getInstance("SHA256withECDSA").run {
                        initVerify(publicKey)
                        update(signed.transcript())
                        verify(phoneControlHex(proof.getString("signature")))
                    })
                    PhoneControlReply.Unlocked(grant.grantId, grant.revision, periodId, 1000, 2000, false)
                }
                "request" -> {
                    val request = body.getJSONObject("request")
                    val operationId = request.getString("operation_id")
                    assertEquals(periodId, request.getString("period_id"))
                    val action = request.getInt("action")
                    requests += action
                    when (action) {
                        48 -> PhoneControlReply.ControllerList(operationId, listOf(controllerId), "")
                        49 -> PhoneControlReply.SessionList(controllerId, operationId,
                            listOf(PhoneControlSessionSummary(subjectId, "Silent Session", "codex", "/project", "ready", false)), "")
                        1 -> PhoneControlReply.SessionPage(controllerId, subjectId, operationId, 1, "ready",
                            listOf(PhoneControlEntry.Message(1, "assistant", "silent conversation", false)), 0, true,
                            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
                        2 -> PhoneControlReply.ActionHistoryPage(operationId, emptyList(), "")
                        else -> throw AssertionError("unexpected action $action")
                    }
                }
                else -> throw AssertionError("unexpected path $path")
            }
        }
        val screen = Robolectric.buildActivity(PhoneControlActivity::class.java)
        val activity = screen.get()
        ReflectionHelpers.getField<ExecutorService>(activity, "networkExecutor").shutdown()
        val executor = PausedExecutorService()
        ReflectionHelpers.setField(activity, "networkExecutor", executor)
        fun drain() = repeat(8) { executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }
        try {
            screen.create()
            ReflectionHelpers.setField(activity, "client", client)
            screen.start().resume().visible()
            drain()
            val row = views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.text.toString().contains("Silent Session") && it.isShown }
            assertTrue(requests.containsAll(listOf(48, 49)))
            row.performClick()
            drain()
            assertTrue(requests.contains(1))
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
                .any { it.isShown && it.text.toString().contains("silent conversation") })
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

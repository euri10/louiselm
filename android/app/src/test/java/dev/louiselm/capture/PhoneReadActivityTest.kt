package dev.louiselm.capture

import android.app.KeyguardManager
import android.content.Intent
import android.os.Build
import android.os.CancellationSignal
import android.os.Looper
import android.os.PowerManager
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.UserNotAuthenticatedException
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.ScrollView
import android.widget.TextView
import java.io.File
import java.nio.ByteBuffer
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.ProviderException
import java.security.spec.X509EncodedKeySpec
import java.security.Signature
import java.util.concurrent.ExecutorService
import javax.crypto.spec.SecretKeySpec
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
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

    private fun seedSavedWork(receiver: String, local: SecretKeySpec): () -> Unit {
        val app = RuntimeEnvironment.getApplication()
        val source = PhoneOfflineSource(receiver, PhoneControlTarget("ab".repeat(16), "cd".repeat(16)),
            "Saved Session", "agent", "/project")
        val drafts = PhoneDraftStore(app.filesDir.resolve("phone-drafts-v1"))
        val draft = PhoneDraft(source, "typed work", emptyList())
        assertEquals(PhoneDraftSave.SAVED, drafts.save(draft, local) { true })
        val offline = PhoneOfflineStore(app.filesDir.resolve("phone-offline-v1"))
        val page = PhoneControlReply.SessionPage(source.target.controllerId, source.target.subjectId, "55".repeat(16),
            4, "ready", listOf(PhoneControlEntry.Message(1, "assistant", "sample", false)), 0, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
        offline.save(source, sequenceOf(page), true, 1, 1, 1_000_000, local) { true }
        val voice = PhoneVoiceStore(app) { local }
        val pending = voice.begin(source, drafts.id(source), requireNotNull(drafts.revision(draft, local)))
        val audio = byteArrayOf(1, 2, 3)
        pending.recording.file.writeBytes(audio)
        val note = voice.finish(pending, 100, false)
        return {
            assertEquals(draft, drafts.list(local).drafts.single())
            assertEquals(page, offline.readPage(source, 0, local))
            assertEquals(note.id, voice.list().records.single().id)
            assertArrayEquals(audio, note.audio.readBytes())
        }
    }

    // Robolectric fixture for keystore2 ResponseCode.LOCKED. Only Android can construct this exception.
    @androidx.annotation.RequiresApi(33)
    private fun lockedKeyStore() = ReflectionHelpers.callConstructor(
        android.security.KeyStoreException::class.java,
        ReflectionHelpers.ClassParameter.from(Int::class.javaPrimitiveType, 2),
        ReflectionHelpers.ClassParameter.from(String::class.java, "fixture"),
    )

    @Config(sdk = [30, 34])
    @Test
    fun unlockedScreenWithLockedReadKeyExplainsRecoveryAndKeepsSavedWork() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        val keyguard = app.getSystemService(KeyguardManager::class.java)
        shadowOf(keyguard).setIsDeviceLocked(false)
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        val config = requireNotNull(PairingStore(app).load())
        val act = phoneControlWorkingKey()
        var refusal: Exception? = UserNotAuthenticatedException()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey(): ByteArray = error("No enrollment")
            override fun publicKey() = phoneControlPublicKey(act.public)
            override fun signingOperation(): Signature = throw UserNotAuthenticatedException()
            override fun readSigningOperation(): Signature {
                refusal?.let { throw it }
                return super.readSigningOperation()
            }
        }
        val grant = PhoneControlGrant("11".repeat(16), 1, config.receiverIdentitySha256, phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(app).saveGrant(grant)
        val wrapper = SecretKeySpec(ByteArray(32) { 8 }, "AES")
        val local = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        seedWrappedLocalKey(app, "phone-offline-key-v1", false, local, wrapper, legacy = false)
        seedWrappedLocalKey(app, "phone-draft-key-v1", true, local, wrapper, legacy = false)
        val checkSavedWork = seedSavedWork(grant.receiverIdentity, local)
        var receiverOffline = false
        var proofs = 0
        val client = PhoneControlClient(app, keys) { _, path, _, _ ->
            assertTrue(Looper.myLooper() != Looper.getMainLooper())
            when (path) {
                "challenge" -> if (receiverOffline) PhoneControlReply.Failure(PhoneControlOutcome.UNAVAILABLE, transportFailure = true)
                    else PhoneControlReply.Challenge(grant.grantId, grant.revision, grant.receiverIdentity,
                        "33".repeat(16), "44".repeat(32), 1000)
                "unlock" -> {
                    proofs++
                    PhoneControlReply.Unlocked(grant.grantId, grant.revision, "22".repeat(16), 1000, 2000, false)
                }
                else -> error("Unexpected request $path")
            }
        }
        val screen = Robolectric.buildActivity(PhoneControlActivity::class.java)
        val activity = screen.get()
        val worker = PausedExecutorService()
        for (name in listOf("networkExecutor", "removalExecutor")) {
            ReflectionHelpers.getField<ExecutorService>(activity, name).shutdown()
            ReflectionHelpers.setField(activity, name, worker)
        }
        fun drain() = repeat(8) { worker.runAll(); shadowOf(Looper.getMainLooper()).idle() }
        val labels = views(activity.window.decorView).filterIsInstance<TextView>().filter { it.isShown }
        fun click(id: Int) {
            labels.filterIsInstance<Button>().single { it.text == activity.getString(id) }.performClick()
            drain()
        }
        val advice = "Your phone’s keys are still locked. Lock your phone, then unlock it with your fingerprint or PIN."
        fun checkAdvice() {
            assertFalse(keyguard.isDeviceLocked)
            assertNull(activity.authority.period)
            assertEquals(0, proofs)
            assertEquals(grant, PhoneControlStore(app).grant())
            assertTrue(labels.any { it.text == advice })
            assertFalse(labels.any { it.text == activity.getString(R.string.phone_unavailable) })
        }
        try {
            screen.create()
            ReflectionHelpers.setField(activity, "client", client)
            ReflectionHelpers.setField(activity, "offlineKeyStore", PhoneLocalKeyStore(app, app.filesDir.resolve("phone-offline-v1")) { wrapper })
            ReflectionHelpers.setField(activity, "draftKeyStore", PhoneLocalKeyStore(app, app.filesDir.resolve("phone-drafts-v1"),
                "phone-draft-key-v1", draft = true) { wrapper })
            screen.start().resume().visible()
            drain()
            checkAdvice()
            refusal = ProviderException(UserNotAuthenticatedException())
            click(R.string.phone_refresh)
            checkAdvice()
            if (Build.VERSION.SDK_INT >= 33) {
                refusal = ProviderException(lockedKeyStore())
                click(R.string.phone_refresh)
                checkAdvice()
            }
            checkSavedWork()
            worker.execute {
                assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE), client.prepareUnlock { true })
            }
            drain()
            refusal = KeyPermanentlyInvalidatedException()
            click(R.string.phone_refresh)
            assertTrue(labels.any { it.text == activity.getString(R.string.phone_unavailable) })
            receiverOffline = true
            click(R.string.phone_refresh)
            assertTrue(labels.any { it.text == activity.getString(R.string.notification_offline) })
            receiverOffline = false
            refusal = UserNotAuthenticatedException()
            click(R.string.phone_tools_more)
            click(R.string.home_settings)
            click(R.string.phone_enable)
            checkAdvice()
            shadowOf(keyguard).setIsDeviceLocked(true)
            activity.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF).setPackage(activity.packageName))
            drain()
            refusal = null
            shadowOf(keyguard).setIsDeviceLocked(false)
            activity.sendBroadcast(Intent(Intent.ACTION_USER_PRESENT).setPackage(activity.packageName))
            drain()
            assertEquals(1, proofs)
            assertEquals(grant, activity.authority.period?.grant)
            assertTrue(activity.authority.period?.readOnly == true)
            assertTrue(labels.any { it.text == activity.getString(R.string.setup_ready) })
            assertFalse(labels.any { it.text == advice })
            checkSavedWork()
        } finally {
            screen.close()
            worker.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            worker.shutdownNow()
        }
    }

    @Test
    fun unlockedPhoneReadsAndRestoresSessionWithoutAuthenticating() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions("${app.packageName}.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION")
        shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
        shadowOf(app.getSystemService(PowerManager::class.java)).turnScreenOn(true)
        val wrapper = SecretKeySpec(ByteArray(32) { 8 }, "AES")
        val localKey = SecretKeySpec(ByteArray(32) { 7 }, "AES")
        seedWrappedLocalKey(app, "phone-offline-key-v1", false, localKey, wrapper, legacy = false)
        seedWrappedLocalKey(app, "phone-draft-key-v1", true, localKey, wrapper, legacy = false)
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
        val readInteractions = mutableListOf<Int>()
        var message = "silent conversation"
        var opens = 0
        val client = PhoneControlClient(app, keys) { _, path, body, maySend ->
            assertTrue(Looper.myLooper() != Looper.getMainLooper())
            assertTrue(maySend())
            when (path) {
                "challenge" -> PhoneControlReply.Challenge(grant.grantId, grant.revision, grant.receiverIdentity,
                    "33".repeat(16), "44".repeat(32), 1000)
                "unlock" -> {
                    opens++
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
                        48 -> PhoneControlReply.ControllerList(operationId, listOf(controllerId), "", PhoneEditorState.RUNNING, "ab".repeat(16))
                        49 -> PhoneControlReply.SessionList(controllerId, operationId,
                            listOf(PhoneControlSessionSummary(subjectId, "Silent Session", "codex", "/project", "ready", false, nameTruncated = false)), "", 1, false, 0)
                        1 -> {
                            readInteractions += request.getInt("interaction")
                            val range = ByteBuffer.wrap(phoneControlHex(request.getString("payload")))
                            val before = range.long
                            val limit = range.short.toInt()
                            val entries = (1L..65L).filter { before == 0L || it < before }.takeLast(limit)
                            PhoneControlReply.SessionPage(controllerId, subjectId, operationId, 1, "waiting_permission",
                                entries.map { PhoneControlEntry.Message(it, "assistant", "$message $it", false) },
                                entries.first().takeUnless { it == 1L } ?: 0L, true,
                                PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false),
                                currentPermission = PhoneCurrentPermission("Edit file", listOf("Allow once", "Reject"), false),
                                stopTurnId = "12".repeat(16), operateSessions = false)
                        }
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
        activity.removalExecutor.shutdown()
        ReflectionHelpers.setField(activity, "removalExecutor", executor)
        fun drain() = repeat(8) { executor.runAll(); shadowOf(Looper.getMainLooper()).idle() }
        try {
            screen.create()
            ReflectionHelpers.setField(activity, "client", client)
            ReflectionHelpers.setField(activity, "offlineKeyStore", PhoneLocalKeyStore(activity, File(activity.filesDir, "phone-offline-v1")) { wrapper })
            ReflectionHelpers.setField(activity, "draftKeyStore", PhoneLocalKeyStore(activity, File(activity.filesDir, "phone-drafts-v1"),
                "phone-draft-key-v1", draft = true) { wrapper })
            screen.start().resume().visible()
            drain()
            val row = views(activity.window.decorView).filterIsInstance<PhoneSessionCard>()
                .single { views(it).showsSessionName("Silent Session") }
            assertTrue(requests.containsAll(listOf(48, 49)))
            row.performClick()
            drain()
            assertTrue(requests.contains(1))
            assertFalse(views(activity.window.decorView).any { it is android.widget.EditText && it.isShown })
            val visible = views(activity.window.decorView).filterIsInstance<TextView>().filter { it.isShown }
            assertTrue(visible.any { it.text.toString() == "Read only. Reply in Neovim." })
            assertTrue(visible.any { it.text.toString().contains("Edit file") })
            assertTrue(visible.any { it.text.toString().contains("Allow once") })
            assertFalse(visible.any { it.text.toString() in setOf("Reply", "Record voice instruction", "Send", "Answer", "Stop Session", "Change settings") })
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
                .any { it.isShown && it.text.toString().contains("silent conversation") })
            views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.text == activity.getString(R.string.phone_load_older) }.performClick()
            drain()
            fun contains(text: String) = views(activity.window.decorView).filterIsInstance<TextView>()
                .any { it.text.toString().contains(text) }
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
                .any { it.text.toString() == "silent conversation 1" && it.contentDescription == activity.getString(R.string.phone_agent_message, "silent conversation 1") })
            val scroll = views(activity.window.decorView).filterIsInstance<ScrollView>().single { it.isShown }
            fun layout() {
                scroll.measure(View.MeasureSpec.makeMeasureSpec(500, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(600, View.MeasureSpec.EXACTLY))
                scroll.layout(0, 0, 500, 600)
            }
            layout()
            scroll.scrollTo(0, 350)
            assertEquals(350, scroll.scrollY)

            val readPeriod = requireNotNull(activity.authority.period)
            message = "stale pre-lock response"
            views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.text.toString() == activity.getString(R.string.phone_refresh) }.performClick()
            executor.runAll() // Network finished; its main-thread response has not run.
            shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(true)
            screen.pause()
            layout() // onPause may hide the conversation before ACTION_SCREEN_OFF is delivered.
            scroll.scrollTo(0, 0)
            activity.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF).setPackage(activity.packageName))
            shadowOf(Looper.getMainLooper()).idle()
            assertNull(activity.sessionScreen.sessionPage)
            assertNull(activity.sessionScreen.browsePage)
            assertFalse(readPeriod.isActive(android.os.SystemClock.elapsedRealtime()))
            assertFalse(contains("silent conversation"))
            assertFalse(contains("stale pre-lock response"))
            layout()
            scroll.scrollTo(0, 0) // The locked page can no longer hold the previous content offset.

            message = "fresh conversation"
            val readsBeforeUnlock = readInteractions.size
            shadowOf(app.getSystemService(KeyguardManager::class.java)).setIsDeviceLocked(false)
            screen.resume()
            drain()
            layout()
            assertEquals(2, opens)
            assertEquals(PhoneControlTarget(controllerId, subjectId), activity.sessionScreen.target)
            assertTrue(views(activity.window.decorView).filterIsInstance<TextView>()
                .any { it.text.toString() == "fresh conversation 1" && it.contentDescription == activity.getString(R.string.phone_agent_message, "fresh conversation 1") })
            assertFalse(contains("stale pre-lock response"))
            assertTrue(readInteractions.size > readsBeforeUnlock)
            assertTrue(readInteractions.drop(readsBeforeUnlock).all { it == 0 })
            assertEquals(350, scroll.scrollY)

            // Closing the read lease must not trap an unlocked operator in a local-only view.
            fun button(id: Int) = views(activity.window.decorView).filterIsInstance<Button>()
                .single { it.text.toString() == activity.getString(id) }
            if (!button(R.string.phone_saved).isShown) button(R.string.phone_tools_more).performClick()
            button(R.string.phone_saved).performClick()
            drain()
            activity.savedRows("Offline").single { it.contentDescription.contains("Silent Session") }.performClick()
            drain()
            val keyguard = shadowOf(app.getSystemService(KeyguardManager::class.java))
            keyguard.setIsDeviceLocked(true)
            activity.sendBroadcast(Intent(Intent.ACTION_SCREEN_OFF).setPackage(activity.packageName))
            drain()
            keyguard.setIsDeviceLocked(false)
            activity.sendBroadcast(Intent(Intent.ACTION_USER_PRESENT).setPackage(activity.packageName))
            drain()
            assertTrue(contains(activity.getString(R.string.phone_offline_stale)))
            assertTrue(button(R.string.phone_sessions).isShown)
            button(R.string.phone_sessions).performClick()
            drain()
            assertTrue(views(activity.conversation).filterIsInstance<Button>().any { it.isSelected && it.text.startsWith("Offline") })
            button(R.string.phone_sessions).performClick()
            drain()
            assertTrue(views(activity.window.decorView).filterIsInstance<PhoneSessionCard>()
                .any { views(it).showsSessionName("Silent Session") })
        } finally {
            screen.close()
            executor.runAll()
            shadowOf(Looper.getMainLooper()).idle()
            executor.shutdownNow()
        }
    }
}

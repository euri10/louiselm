package dev.louiselm.capture

import android.content.Context
import java.io.File
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.PublicKey
import java.security.Signature
import java.security.SignatureException
import java.security.KeyFactory
import java.security.spec.X509EncodedKeySpec
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements

/** Models an authentication-per-use Keystore operation: updates require a prompt first. */
internal class AuthGatedSignature : Signature("SHA256withECDSA") {
    private val delegate = Signature.getInstance("SHA256withECDSA")
    var authenticated = false

    override fun engineInitSign(key: PrivateKey) = delegate.initSign(key)
    override fun engineInitVerify(key: PublicKey) = delegate.initVerify(key)
    override fun engineUpdate(value: Byte) {
        if (!authenticated) throw SignatureException("authentication required before update")
        delegate.update(value)
    }
    override fun engineUpdate(bytes: ByteArray, offset: Int, length: Int) {
        if (!authenticated) throw SignatureException("authentication required before update")
        delegate.update(bytes, offset, length)
    }
    override fun engineSign(): ByteArray = delegate.sign()
    override fun engineVerify(signature: ByteArray): Boolean = delegate.verify(signature)
    @Deprecated("Required by Signature")
    @Suppress("DEPRECATION")
    override fun engineSetParameter(name: String, value: Any) = delegate.setParameter(name, value)
    @Deprecated("Required by Signature")
    @Suppress("DEPRECATION")
    override fun engineGetParameter(name: String): Any = delegate.getParameter(name)
}

@Implements(PairingStore::class, isInAndroidSdk = false)
class PhoneControlPairingFixture {
    @Implementation(methodName = "load")
    internal fun load(): PairingConfig? {
        val preferences = RuntimeEnvironment.getApplication().getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE)
        if (!preferences.getBoolean("paired", true)) return null
        return PairingConfig(preferences.getString("url", "https://192.0.2.1") ?: "", preferences.getString("receiver", "aa".repeat(32)) ?: "",
            "fixture", preferences.getString("credential", "dummy") ?: "")
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], shadows = [PhoneControlPairingFixture::class], instrumentedPackages = ["dev.louiselm.capture"])
class PhoneControlClientTest {
    @Test
    @Config(shadows = [PhoneControlPairingFixture::class, SetupReceiverFixture::class])
    fun onlyRevocationOrConfirmedForgetClearsApprovalAndOfflineCopies() {
        val app = RuntimeEnvironment.getApplication()
        val receiver = "ab".repeat(32)
        app.getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE).edit()
            .putString("receiver", receiver).putString("credential", "cd".repeat(32)).commit()
        val enrolled = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey() = publicKey()
            override fun publicKey() = phoneControlPublicKey(enrolled.public)
            override fun signingOperation(): Signature = error("No Act proof")
        }
        val config = requireNotNull(PairingStore(app).load())
        val grant = PhoneControlGrant("11".repeat(16), 1, receiver, phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        val store = PhoneControlStore(app)
        val offline = PhoneOfflineStore(File(app.filesDir, "phone-offline-v1"))
        val key = javax.crypto.spec.SecretKeySpec(ByteArray(32) { 7 }, "AES")
        val target = PhoneControlTarget("33".repeat(16), "44".repeat(16))
        val source = PhoneOfflineSource(receiver, target, "saved", "agent", "/project")
        val page = PhoneControlReply.SessionPage(target.controllerId, target.subjectId, "55".repeat(16),
            4, "ready", listOf(PhoneControlEntry.Message(1, "assistant", "text", false)), 0, true,
            PhoneHistorySource("not_applicable", "unavailable", "unknown", false, false))
        for (forgotten in listOf(false, true)) {
            store.saveGrant(grant)
            offline.allowReceiver(receiver)
            offline.save(source, sequenceOf(page), true, 1, 1, 1_000_000, key) { true }
            var outcome = PhoneControlOutcome.UNAUTHENTICATED
            val client = PhoneControlClient(app, keys) { _, _, _, _ -> PhoneControlReply.Failure(outcome) }
            fun read() = java.util.concurrent.FutureTask {
                client.openRead { true }
            }.also { Thread(it).start() }.get()
            SetupReceiverFixture.reply = "paired"
            assertEquals(PhoneControlResult.Failure(outcome), read())
            assertEquals(grant, store.grant())
            assertEquals(page, offline.readPage(source, 0, key))
            if (forgotten) SetupReceiverFixture.reply = "unknown_pairing" else outcome = PhoneControlOutcome.REVOKED
            assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.REVOKED), read())
            assertEquals(null, store.grant())
            assertTrue(offline.listAll(key).copies.isEmpty())
            assertTrue(PairingStore(app).load() == config)
        }
    }

    @Test
    fun signedNotificationResolutionRejectsWrongOperationAndLockedPeriods() {
        val context = RuntimeEnvironment.getApplication()
        context.getSharedPreferences("phone-control-v1", Context.MODE_PRIVATE).edit().clear().commit()
        context.getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE).edit().clear().commit()
        val enrolled = phoneControlWorkingKey()
        val working = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey() = phoneControlPublicKey(enrolled.public)
            override fun publicKey() = phoneControlPublicKey(enrolled.public)
            override fun signingOperation() = Signature.getInstance("SHA256withECDSA").apply { initSign(enrolled.private) }
        }
        val config = PairingStore(context).load()!!
        val grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(context).saveGrant(grant)
        val period = PhoneControlPeriod(grant, "22".repeat(16), working.private, 0, readOnly = true)
        val reference = "cc".repeat(16)
        var checking = false
        var mismatch = false
        val client = PhoneControlClient(context, keys) { _, path, body, _ ->
            assertEquals("request", path)
            val wire = body.getJSONObject("request")
            assertEquals(90, wire.getInt("action"))
            assertEquals(if (checking) 0L else 17L, wire.getLong("expected_revision"))
            assertEquals(if (checking) "02$reference" else "01$reference", wire.getString("payload"))
            assertEquals(if (checking) 0 else 1, wire.getInt("interaction"))
            val operation = wire.getString("operation_id")
            val request = PhoneControlRequest(grant.grantId, grant.revision, period.periodId, grant.receiverIdentity,
                wire.getString("controller_id"), wire.getString("subject_id"), phoneControlHex(wire.getString("payload")),
                operation, if (checking) 0 else 17, !checking, action = 90)
            assertTrue(Signature.getInstance("SHA256withECDSA").run {
                initVerify(working.public)
                update(request.transcript())
                verify(phoneControlHex(wire.getString("signature")))
            })
            val id = if (mismatch) "00".repeat(16) else operation
            if (checking) parsePhoneControlReply("""{"v":1,"type":"notification_check","request_id":"$id",
                "cleared":[{"generation":17,"reference":"$reference",
                "controller_id":"${"aa".repeat(16)}","subject_id":"${"bb".repeat(16)}"}]}""".toByteArray())
            else parsePhoneControlReply("""{"v":1,"type":"notification_target","request_id":"$id",
                "controller_id":"${"aa".repeat(16)}","subject_id":"${"bb".repeat(16)}"}""".toByteArray())
        }
        fun read() = client.resolveNotification(period, reference, 17, 1) { true }
        assertEquals(PhoneControlResult.Value(PhoneControlTarget("aa".repeat(16), "bb".repeat(16))), read())
        mismatch = true
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), read())
        checking = true
        fun check() = client.checkNotifications(period, listOf(reference), 1) { true }
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), check())
        mismatch = false
        assertEquals(PhoneControlResult.Value(mapOf(WakeReference(17, reference) to
            PhoneControlTarget("aa".repeat(16), "bb".repeat(16)))), check())
        period.lock()
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED), check())
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED), read())
    }

    @Test
    fun signedNotificationCheckRejectsContradictoryOrMalformedProof() {
        val row = """{"generation":17,"reference":"${"cc".repeat(16)}",
            "controller_id":"${"aa".repeat(16)}","subject_id":"${"bb".repeat(16)}"}"""
        fun parse(rows: String) = parsePhoneControlReply(
            """{"v":1,"type":"notification_check","request_id":"${"ab".repeat(16)}","cleared":[$rows]}""".toByteArray(),
        )
        assertTrue(parse(row) is PhoneControlReply.NotificationCheck)
        for (invalid in listOf(row.replace(":17", ":0"), row.replace("cc", "00"), row.replace("bb", "00"),
            row.replace("aa", "AA"), row.replace("{", """{"extra":1,"""), "$row,${row.replace(":17", ":18")}")) {
            assertEquals(PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED), parse(invalid))
        }
    }

    @Test
    fun signedReadTargetsExactSessionAndRejectsLateOrMismatchedReplies() {
        val context = RuntimeEnvironment.getApplication()
        context.getSharedPreferences("phone-control-v1", Context.MODE_PRIVATE).edit().clear().commit()
        context.getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE).edit().clear().commit()
        val enrolled = phoneControlWorkingKey()
        val working = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey() = phoneControlPublicKey(enrolled.public)
            override fun publicKey() = phoneControlPublicKey(enrolled.public)
            override fun signingOperation() = Signature.getInstance("SHA256withECDSA").apply { initSign(enrolled.private) }
        }
        val config = PairingStore(context).load()!!
        val grant = PhoneControlGrant("11".repeat(16), 1, "aa".repeat(32), phoneControlPairingBinding(config),
            phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey())), TEST_PHONE_READ_KEY_HASH)
        PhoneControlStore(context).saveGrant(grant)
        val period = PhoneControlPeriod(grant, "22".repeat(16), working.private, 0)
        var mismatched = false
        var mayDeliver = true
        var expectedBefore = 0L
        var expectedLimit = 50
        var expectedRevision = 0L
        var expectedInteraction = true
        var badRevision = false
        var badCursor = false
        var skippedCursor = 0L
        var partialPage = false
        val transport: PhoneControlTransport = { _, path, body, _ ->
            assertEquals("request", path)
            val wire = body.getJSONObject("request")
            assertArrayEquals(phoneControlReadPayload(expectedBefore, expectedLimit), phoneControlHex(wire.getString("payload")))
            assertEquals(expectedRevision, wire.getLong("expected_revision"))
            assertEquals(if (expectedInteraction) 1 else 0, wire.getInt("interaction"))
            val request = PhoneControlRequest(grant.grantId, grant.revision, period.periodId, grant.receiverIdentity,
                wire.getString("controller_id"), wire.getString("subject_id"), phoneControlHex(wire.getString("payload")),
                wire.getString("operation_id"), wire.getLong("expected_revision"), wire.getInt("interaction") == 1)
            assertTrue(Signature.getInstance("SHA256withECDSA").run {
                initVerify(working.public)
                update(request.transcript())
                verify(phoneControlHex(wire.getString("signature")))
            })
            PhoneControlReply.SessionPage(request.controllerId, if (mismatched) "44".repeat(16) else request.subjectId,
                request.operationId, if (badRevision) expectedRevision + 1 else if (expectedRevision == 0L) 1 else expectedRevision,
                "ready", if (badCursor) listOf(PhoneControlEntry.Message(expectedBefore, "user", "wrong page", false))
                    else if (partialPage) listOf(PhoneControlEntry.Message(40, "user", "visible", false)) else emptyList(),
                skippedCursor, skippedCursor == 0L,
                PhoneHistorySource("not_applicable", "unavailable", "unknown", skippedCursor != 0L, false))
        }
        val client = PhoneControlClient(context, keys, transport)
        val target = PhoneControlTarget("33".repeat(16), "44".repeat(16))
        // Online reads do not require the optional download store to be writable.
        File(context.filesDir, "phone-offline-v1").writeText("unavailable")
        assertTrue(client.readSession(period, target, 1) { mayDeliver } is PhoneControlResult.Value)
        expectedBefore = 42
        expectedLimit = 12
        expectedRevision = 7
        expectedInteraction = false
        assertTrue(client.readSession(period, target, 1, before = expectedBefore, limit = expectedLimit,
            expectedRevision = expectedRevision, interaction = false) { mayDeliver } is PhoneControlResult.Value)
        badRevision = true
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED),
            client.readSession(period, target, 1, before = expectedBefore, limit = expectedLimit,
                expectedRevision = expectedRevision, interaction = false) { mayDeliver })
        badRevision = false
        badCursor = true
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED),
            client.readSession(period, target, 1, before = expectedBefore, limit = expectedLimit,
                expectedRevision = expectedRevision, interaction = false) { mayDeliver })
        badCursor = false
        skippedCursor = 41
        assertTrue(client.readSession(period, target, 1, before = expectedBefore, limit = expectedLimit,
            expectedRevision = expectedRevision, interaction = false) { mayDeliver } is PhoneControlResult.Value)
        partialPage = true
        skippedCursor = 39
        assertTrue(client.readSession(period, target, 1, before = expectedBefore, limit = expectedLimit,
            expectedRevision = expectedRevision, interaction = false) { mayDeliver } is PhoneControlResult.Value)
        partialPage = false
        skippedCursor = 42
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED),
            client.readSession(period, target, 1, before = expectedBefore, limit = expectedLimit,
                expectedRevision = expectedRevision, interaction = false) { mayDeliver })
        skippedCursor = 0
        expectedBefore = 0
        expectedLimit = 50
        expectedRevision = 0
        expectedInteraction = true
        mismatched = true
        val other = PhoneControlTarget(target.controllerId, "55".repeat(16))
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), client.readSession(period, other, 2) { mayDeliver })
        mayDeliver = false
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE), client.readSession(period, target, 3) { mayDeliver })
        period.lock()
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.EXPIRED), client.readSession(period, target, 4) { true })
    }

    @Test
    fun lostSubmissionNeedsBothPendingHashesBeforeComparison() {
        val context = RuntimeEnvironment.getApplication()
        val store = PhoneControlStore(context)
        store.clear()
        val pair = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun signingOperation(): Signature = error("No signing during enrollment")
            override fun enrollmentPublicKey() = phoneControlPublicKey(pair.public)
            override fun publicKey() = phoneControlPublicKey(pair.public)
        }
        val act = phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey()))
        val id = "11".repeat(16)
        var returnedId = id
        var returnedAct = act
        var read = "99".repeat(32)
        var submits = 0
        val client = PhoneControlClient(context, keys) { _, path, _, _ ->
            when (path) {
                "enrollment/offer" -> PhoneControlReply.Offer(id, "00123456", "aa".repeat(32), 1000)
                "enrollment/submit" -> {
                    submits++
                    throw java.io.IOException()
                }
                else -> parsePhoneControlReply("""{"v":2,"type":"enrollment_pending","enrollment_id":"$returnedId",
                    "matching_code":"00123456","enrolled_key_hash":"$returnedAct","read_key_hash":"$read"}""".toByteArray())
            }
        }
        assertTrue(client.enroll { true } is PhoneControlResult.Failure)
        assertTrue(requireNotNull(store.pending()).matchingCode.isNullOrEmpty())
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), client.checkEnrollment { true })
        read = TEST_PHONE_READ_KEY_HASH
        returnedAct = "22".repeat(32)
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), client.checkEnrollment { true })
        returnedAct = act
        returnedId = "33".repeat(16)
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), client.checkEnrollment { true })
        assertTrue(requireNotNull(store.pending()).matchingCode.isNullOrEmpty())
        returnedId = id
        val checked = (client.checkEnrollment { true } as PhoneControlResult.Value).value as PhoneControlStatus.Pending
        assertTrue(checked.value.matchingCode == "00123456")
        assertEquals(1, submits)
    }

    @Test
    fun enrollmentAndUnlockBindTheReceiverPairingAndBothKeys() {
        val fixture = JSONObject(requireNotNull(javaClass.getResourceAsStream("/phone-control-v1.json"))
            .bufferedReader().use { it.readText() }).getJSONObject("keys").getJSONObject("enrolled")
        val fixtureKey = KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(phoneControlHex(fixture.getString("spki"))))
        assertArrayEquals(phoneControlHex(fixture.getString("sec1"), 65), phoneControlPublicKey(fixtureKey))
        val context = RuntimeEnvironment.getApplication()
        context.getSharedPreferences("phone-control-v1", Context.MODE_PRIVATE).edit().clear().commit()
        context.getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE).edit().clear().commit()
        val pair = phoneControlWorkingKey()
        val keys = object : TestPhoneControlKeyAccess() {
            override fun enrollmentPublicKey() = phoneControlPublicKey(pair.public)
            override fun publicKey() = phoneControlPublicKey(pair.public)
            override fun signingOperation(): Signature = AuthGatedSignature().apply {
                initSign(pair.private)
            }
        }
        val keyHash = phoneControlHex(MessageDigest.getInstance("SHA-256").digest(keys.publicKey()))
        val calls = mutableListOf<String>()
        var wrongReceiver = false
        var wrongReadHash = true
        val remote: PhoneControlTransport = { _, path, body, maySend ->
            assertTrue(maySend())
            calls += path
            when (path) {
                "enrollment/offer" -> PhoneControlReply.Offer("11".repeat(16), "00123456", "aa".repeat(32), 1000)
                "enrollment/submit" -> {
                    assertEquals(phoneControlHex(keys.publicKey()), body.getString("enrolled_key"))
                    assertEquals(phoneControlHex(keys.readPublicKey()), body.getString("read_key"))
                    PhoneControlReply.Pending("11".repeat(16), "00123456", keyHash, TEST_PHONE_READ_KEY_HASH)
                }
                "enrollment/status" -> PhoneControlReply.Granted("11".repeat(16), "22".repeat(16), 3, keyHash, "aa".repeat(32),
                    if (wrongReadHash) "77".repeat(32) else TEST_PHONE_READ_KEY_HASH)
                "challenge" -> PhoneControlReply.Challenge("22".repeat(16), 3,
                    (if (wrongReceiver) "bb" else "aa").repeat(32), "33".repeat(16), "44".repeat(32), 1000)
                "unlock" -> {
                    val proof = body.getJSONObject("proof")
                    val signed = PhoneControlProof(proof.getString("grant_id"), proof.getLong("grant_revision"),
                        proof.getString("enrolled_key_hash"), proof.getString("receiver_identity"),
                        proof.getString("challenge_id"), proof.getString("challenge"), proof.getString("working_key"))
                    assertTrue(Signature.getInstance("SHA256withECDSA").run {
                        initVerify(pair.public)
                        update(signed.transcript())
                        verify(phoneControlHex(proof.getString("signature")))
                    })
                    PhoneControlReply.Unlocked("22".repeat(16), 3, "55".repeat(16), 1000, 2000)
                }
                else -> throw AssertionError("unexpected request $path")
            }
        }
        val client = PhoneControlClient(context, keys, remote)
        val config = requireNotNull(PairingStore(context).load())
        val oldGrant = JSONObject().put("id", "44".repeat(16)).put("revision", 1)
            .put("receiver", config.receiverIdentitySha256).put("pairing", phoneControlPairingBinding(config)).put("key", keyHash)
            .toString()
        val preferences = context.getSharedPreferences("phone-control-v1", Context.MODE_PRIVATE)
        assertTrue(preferences.edit().putString("grant", oldGrant).commit())
        assertEquals(PhoneControlResult.Value(PhoneControlStatus.Disabled), client.status())
        assertEquals(oldGrant, preferences.getString("grant", null))
        val pending = (client.enroll { true } as PhoneControlResult.Value).value
        assertEquals("00123456", pending.matchingCode)
        assertEquals(TEST_PHONE_READ_KEY_HASH, pending.readKeyHash)
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), client.checkEnrollment { true })
        wrongReadHash = false
        val grant = ((client.checkEnrollment { true } as PhoneControlResult.Value).value as PhoneControlStatus.Granted).value
        assertEquals("22".repeat(16), grant.grantId)
        assertEquals(TEST_PHONE_READ_KEY_HASH, grant.readKeyHash)
        wrongReceiver = true
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED), client.prepareUnlock { true })
        wrongReceiver = false
        val preparation = client.prepareUnlock { true }
        assertTrue("preparing the biometric prompt must not update an unauthenticated Keystore operation", preparation is PhoneControlResult.Value)
        val discarded = (preparation as PhoneControlResult.Value).value
        (discarded.signing as AuthGatedSignature).authenticated = true
        discarded.signing.update(discarded.proof.transcript())
        val obsoleteSignature = discarded.signing.sign()
        discarded.discard()
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE),
            client.finishUnlock(discarded, obsoleteSignature, 10) { true })
        val prepared = (client.prepareUnlock { true } as PhoneControlResult.Value).value
        (prepared.signing as AuthGatedSignature).authenticated = true
        prepared.signing.update(prepared.proof.transcript())
        val period = (client.finishUnlock(prepared, prepared.signing.sign(), 10) { true } as PhoneControlResult.Value).value
        assertTrue(period.isActive(11))
        assertEquals(listOf("enrollment/offer", "enrollment/submit", "enrollment/status", "enrollment/status",
            "challenge", "challenge", "challenge", "unlock"), calls)
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE), client.prepareUnlock { false })
        assertEquals(8, calls.size)
        val pairing = context.getSharedPreferences("control-pairing-fixture", Context.MODE_PRIVATE)
        pairing.edit().putString("url", "https://192.0.2.2").commit()
        assertTrue((client.status() as PhoneControlResult.Value).value is PhoneControlStatus.Granted)
        pairing.edit().putString("credential", "replacement").commit()
        assertEquals(PhoneControlResult.Failure(PhoneControlOutcome.REVOKED), client.status())
        PhoneControlStore(context).saveGrant(grant)
        pairing.edit().putBoolean("paired", false).commit()
        assertEquals(PhoneControlResult.Value(PhoneControlStatus.Unpaired), client.status())
        assertEquals(null, PhoneControlStore(context).grant())
    }
}

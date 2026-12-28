package dev.louiselm.capture

import android.content.Context
import androidx.work.Data
import androidx.work.ListenableWorker.Result
import org.json.JSONException
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import java.io.InputStream
import java.io.OutputStream
import java.net.URL
import java.security.cert.Certificate
import java.util.concurrent.Executors
import javax.net.ssl.HttpsURLConnection

internal fun firebaseFixture(project: String = "fixture-project") =
    FirebaseSettings(project, "123456789", "1:123456789:android:0a1b2c", "AIzaFixture-Key_00000000000000")

@RunWith(RobolectricTestRunner::class)
@Config(
    sdk = [30, 37],
    shadows = [AttentionFixturePairing::class, PushEndpoint::class, MessagingRegistrationShadow::class, InstallationShadow::class],
    instrumentedPackages = ["dev.louiselm.capture"],
)
class FirebaseSettingsTest {
    private val context: CaptureApplication = RuntimeEnvironment.getApplication() as CaptureApplication
    private val state = AttentionState(context)

    @After
    fun stopFirebase() {
        activeFirebase(context)?.delete()
        PushEndpoint.reset()
        MessagingRegistrationShadow.reset()
        InstallationShadow.reset()
    }

    private fun work(attempts: Int = 0): Result {
        org.robolectric.Shadows.shadowOf(context).grantPermissions(android.Manifest.permission.ACCESS_LOCAL_NETWORK)
        val input = Data.Builder().putString("pairing-owner", state.owner()).build()
        val executor = Executors.newSingleThreadExecutor()
        return try {
            executor.submit<Result> { AttentionWorker(context, uploadParameters(input, attempts)).doWork() }.get()
        } finally {
            executor.shutdownNow()
        }
    }

    @Test
    fun onlyCompleteSettingsAreAccepted() {
        val good = firebaseFixture()
        assertEquals(good, FirebaseSettings.parse(good.json()))
        assertFalse(good.toString().contains(good.apiKey))
        for ((name, bad) in listOf<Pair<String, Any?>>(
            "v" to 2, "v" to null, "project_id" to "UPPER", "project_id" to null, "sender_id" to "12x", "sender_id" to 123456789,
            "app_id" to "1:999:android:0a", "app_id" to "1:123456789:ios:0a", "app_id" to "",
            "api_key" to "short", "api_key" to "x".repeat(129), "api_key" to "has space 000000000000",
        )) {
            try {
                FirebaseSettings.parse(JSONObject(good.json()).put(name, bad).toString())
                fail("$name=$bad")
            } catch (_: IllegalArgumentException) {
            } catch (_: JSONException) {
            }
        }
    }

    @Test
    fun aNewProcessStartsWithTheSavedSettingsAndIgnoresDamagedOnes() {
        assertNull(activeFirebase(context))
        context.onCreate()
        assertNull(activeFirebase(context))
        useFirebaseSettings(context, firebaseFixture())
        checkNotNull(activeFirebase(context)).delete()
        // Android may start the app only to deliver a message.
        context.onCreate()
        assertEquals("fixture-project", activeFirebase(context)?.options?.projectId)
        checkNotNull(activeFirebase(context)).delete()
        for (damaged in listOf("", "not json", "{}", """{"v":1,"project_id":"fixture-project"}""")) {
            context.getSharedPreferences("firebase-app", Context.MODE_PRIVATE).edit().putString("settings", damaged).commit()
            context.onCreate()
            assertNull(savedFirebaseSettings(context))
            assertNull(activeFirebase(context))
        }
    }

    @Test
    fun settingsFromTheLaptopRegisterThisPhone() {
        assertTrue(state.enable())
        assertEquals(Result.success(), work())
        assertEquals(listOf("GET /v1/attention/app/${context.packageName}", "PUT /v1/attention/installation"), PushEndpoint.requests)
        assertEquals(state.owner(), state.readyOwner())
        assertNotNull(activeFirebase(context))
        assertEquals("auto:true", InstallationShadow.calls.last())
    }

    @Test
    fun laptopWithoutSettingsIsReportedAndCanBeFixedLater() {
        assertTrue(state.enable())
        val owner = checkNotNull(state.owner())
        PushEndpoint.settings = { 404 to "" }
        assertEquals(Result.success(), work())
        assertTrue(state.isUnconfigured(owner))
        assertNull(state.readyOwner())
        assertNull(activeFirebase(context))
        assertTrue(InstallationShadow.calls.isEmpty())

        PushEndpoint.settings = { 200 to firebaseFixture().json() }
        assertEquals(Result.success(), work())
        assertFalse(state.isUnconfigured(owner))
        assertEquals(owner, state.readyOwner())

        // The laptop loses its settings again: stop claiming that notifications are on.
        PushEndpoint.settings = { 404 to "" }
        assertEquals(Result.success(), work())
        assertTrue(state.isUnconfigured(owner))
        assertNull(state.readyOwner())
        assertEquals("auto:false", InstallationShadow.calls.last())
    }

    @Test
    fun badAnswersNeverStartFirebase() {
        assertTrue(state.enable())
        for ((reply, expected) in listOf(
            (200 to "{}") to Result.failure(),
            (200 to "not json") to Result.failure(),
            (200 to JSONObject(firebaseFixture().json()).put("app_id", "1:1:android:0a").toString()) to Result.failure(),
            (401 to "") to Result.failure(),
            (503 to "") to Result.retry(),
        )) {
            PushEndpoint.settings = { reply }
            assertEquals(reply.toString(), expected, work())
            assertNull(activeFirebase(context))
            assertNull(state.readyOwner())
        }
        PushEndpoint.settings = { throw java.net.ConnectException() }
        assertEquals(Result.retry(), work())
        assertTrue(InstallationShadow.calls.isEmpty())
    }
}

/** Exercises the real requests without opening a socket. */
@Implements(PinnedHttps::class, isInAndroidSdk = false)
class PushEndpoint {
    companion object {
        val requests = mutableListOf<String>()
        var settings: () -> Pair<Int, String> = { 200 to firebaseFixture().json() }

        fun reset() {
            requests.clear()
            settings = { 200 to firebaseFixture().json() }
        }

        @JvmStatic
        @Implementation
        fun connection(value: String, @Suppress("UNUSED_PARAMETER") receiverIdentitySha256: String): HttpsURLConnection =
            object : HttpsURLConnection(URL(value)) {
                private val reply by lazy {
                    check(getRequestProperty("Authorization") == "Bearer dummy")
                    requests += "$requestMethod ${url.path}"
                    if (url.path.contains("/app/")) settings() else 204 to ""
                }
                override fun getOutputStream(): OutputStream = OutputStream.nullOutputStream()
                override fun getResponseCode(): Int = reply.first
                override fun getInputStream(): InputStream = reply.second.byteInputStream()
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getCipherSuite(): String = error("unused")
                override fun getLocalCertificates(): Array<Certificate>? = null
                override fun getServerCertificates(): Array<Certificate> = error("unused")
            }
    }
}

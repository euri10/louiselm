package dev.louiselm.capture

import android.os.Looper
import androidx.work.ListenableWorker.Result
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import java.io.OutputStream
import java.io.RandomAccessFile
import java.net.URL
import java.security.cert.Certificate
import java.security.cert.CertificateException
import java.util.concurrent.Executors
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLHandshakeException

@RunWith(RobolectricTestRunner::class)
@Config(
    sdk = [34],
    shadows = [AttentionFixturePairing::class, UploadEndpoint::class],
    instrumentedPackages = ["dev.louiselm.capture"],
)
class UploadQueueTest {
    private val application = RuntimeEnvironment.getApplication()
    private val owner = "aa".repeat(32)
    private val store = CaptureStore(application)
    private val sent = mutableListOf<String>()

    @After
    fun clearEndpoint() {
        UploadEndpoint.respond = { error("unexpected upload") }
    }

    private fun queue(firstBytes: Long = 1): Pair<CaptureRecord, CaptureRecord> {
        val (a, b) = List(2) { store.begin() }.sortedBy { it.id }
        RandomAccessFile(a.file, "rw").use { it.setLength(firstBytes) }
        b.file.writeBytes(byteArrayOf(1))
        return store.complete(a, 1000, owner) to store.complete(b, 1000, owner)
    }

    @Test
    fun oversizedRecordingDoesNotStrandNextRecording() {
        val (a, b) = queue(20L * 1024 * 1024 + 1)
        UploadEndpoint.respond = { id ->
            sent.add(id)
            if (id == a.id) 413 else 201
        }

        assertEquals(Result.success(), sync())
        assertEquals(Result.success(), sync())

        val restarted = CaptureStore(application)
        val status = restarted.queueStatus()
        assertEquals(1, status.pending)
        assertEquals(listOf(b.id), sent)
        assertEquals(a, restarted.find(a.id))
        assertEquals(1, status.attention)
        assertEquals(application.getString(R.string.capture_too_large, a.id), status.latestFailure)
    }

    @Test
    fun receiverSizeRejectionSurvivesBackoffAndRestartUntilMigration() {
        val (a, b) = queue(20L * 1024 * 1024)
        UploadEndpoint.respond = { id ->
            sent.add(id)
            when {
                id == a.id -> 413
                sent.size == 2 -> 503
                else -> 201
            }
        }

        assertEquals(Result.retry(), sync())
        assertEquals(Result.success(), sync())
        assertEquals(Result.success(), sync())

        assertEquals(listOf(a.id, b.id, b.id), sent)
        assertEquals(a, store.find(a.id))
        assertEquals(1, store.pendingOwnedBy(owner))
        assertEquals(1, store.queueStatus().attention)
        assertEquals(application.getString(R.string.capture_too_large, a.id), store.queueStatus().latestFailure)
        val other = "bb".repeat(32)
        assertEquals(1, store.migratePending(owner, other))
        assertEquals(listOf(a), store.uploadableFor(other))
        assertEquals(0, store.queueStatus().attention)
    }

    @Test
    fun migrationDuringRejectionStopsOldReceiver() {
        val (a, b) = queue()
        val other = "bb".repeat(32)
        UploadEndpoint.respond = { id ->
            sent.add(id)
            store.migratePending(owner, other)
            413
        }
        assertEquals(Result.success(), sync())
        assertEquals(listOf(a.id), sent)
        assertEquals(listOf(a, b), store.uploadableFor(other))
        assertEquals(0, store.queueStatus().attention)
    }

    @Test
    fun credentialsAndCertificateFailuresStopTheWholeQueueUntilRecovery() {
        val (a, b) = queue()
        UploadEndpoint.respond = { id ->
            sent.add(id)
            when (sent.size) {
                1 -> 401
                2 -> 403
                3 -> throw SSLHandshakeException("fixture").apply { initCause(CertificateException()) }
                else -> 200
            }
        }
        for (reason in listOf("(401)", "(403)", "identity")) {
            assertTrue(sync() is Result.Failure)
            assertTrue(store.queueStatus().latestFailure.orEmpty().contains(reason))
            assertEquals(2, store.pendingOwnedBy(owner))
        }
        assertEquals(Result.success(), sync())
        assertEquals(listOf(a.id, a.id, a.id, a.id, b.id), sent)
        assertEquals(0, store.queueStatus().pending)
    }

    private fun sync(): Result {
        val executor = Executors.newSingleThreadExecutor()
        return try {
            executor.submit<Result> { UploadWorker(application, uploadParameters()).doWork() }.get()
        } finally {
            executor.shutdownNow()
        }
    }
}

// Exercise the real PUT and response handling without opening a socket.
@Implements(PinnedHttps::class, isInAndroidSdk = false)
class UploadEndpoint {
    companion object {
        var respond: (String) -> Int = { error("unexpected upload") }

        @JvmStatic
        @Implementation
        fun connection(value: String, receiverIdentitySha256: String): HttpsURLConnection {
            check(Looper.myLooper() != Looper.getMainLooper())
            check(receiverIdentitySha256 == "aa".repeat(32))
            return object : HttpsURLConnection(URL(value)) {
                override fun getOutputStream(): OutputStream = OutputStream.nullOutputStream()
                override fun getResponseCode(): Int = respond(url.path.substringAfterLast('/'))
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getCipherSuite(): String = error("unused")
                override fun getLocalCertificates(): Array<Certificate>? = null
                override fun getServerCertificates(): Array<Certificate> = error("unused")
            }
        }
    }
}

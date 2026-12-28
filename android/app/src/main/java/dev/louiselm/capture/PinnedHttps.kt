package dev.louiselm.capture

import android.annotation.SuppressLint
import org.json.JSONException
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.net.URL
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.HostnameVerifier
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

internal class ExpiredPairingOffer : IllegalArgumentException("pairing QR has expired")

/** The phone and the receiver speak different versions of the paired HTTPS interface. */
internal class UnsupportedReceiver(receiverTooOld: Boolean) : Exception("receiver interface is unsupported") {
    val explanation = if (receiverTooOld) R.string.receiver_too_old else R.string.app_too_old
}

internal data class PairingOffer(
    val receiverUrl: String,
    val receiverIdentitySha256: String,
    val token: String,
    val expiresAtMs: Long,
) {
    override fun toString() = "PairingOffer(redacted)"

    companion object {
        fun parse(payload: String): PairingOffer {
            require(payload.length <= MAX_PAIRING_PAYLOAD) { "pairing QR is too large" }
            val value = try {
                readWireObject(payload.toByteArray())
            } catch (_: IOException) {
                throw IllegalArgumentException("invalid pairing code")
            } catch (_: IllegalStateException) {
                throw IllegalArgumentException("invalid pairing code")
            }
            value.wireKeys("v", "u", "i", "t", "e")
            require(value.wireNumber("v") == 2L) { "pairing QR version is unsupported" }
            val offer = PairingOffer(
                receiverUrl = value.wireString("u").removeSuffix("/"),
                receiverIdentitySha256 = value.wireString("i").lowercase(),
                token = value.wireString("t"),
                expiresAtMs = value.wireNumber("e"),
            )
            require(validReceiverUrl(offer.receiverUrl) && '?' !in offer.receiverUrl) { "pairing receiver URL is invalid" }
            require(decodeSha256(offer.receiverIdentitySha256) != null) { "pairing receiver identity is invalid" }
            require(offer.token.matches(Regex("[a-fA-F0-9]{64}"))) { "pairing token is invalid" }
            if (offer.expiresAtMs < System.currentTimeMillis()) throw ExpiredPairingOffer()
            return offer
        }

        private const val MAX_PAIRING_PAYLOAD = 4_096
    }
}

// Notification registration shares the transport outcomes but cannot reject a recording.
internal sealed interface CaptureUpload {
    data object TooLarge : CaptureUpload
}

internal sealed class UploadAttempt : CaptureUpload {
    data object Success : UploadAttempt()
    data class Retry(val message: String) : UploadAttempt()
    data class OperatorAction(val message: String) : UploadAttempt()
}

internal object PinnedHttps {
    /** Submit one signed voice operation, streaming its immutable audio only for admission. */
    fun phoneVoiceJob(
        config: PairingConfig,
        body: JSONObject,
        audio: CaptureRecord?,
        maySend: () -> Boolean,
    ): PhoneVoiceJobResponse {
        val unavailable = PhoneVoiceJobResponse.Failure(PhoneControlOutcome.UNAVAILABLE)
        return try {
            val bytes = body.toString().toByteArray(Charsets.UTF_8)
            require(bytes.size <= 8192)
            if (!maySend()) return unavailable
            if (audio != null) {
                require(audio.mimeType == "audio/mp4" && audio.bytes in 1..20L * 1024 * 1024)
                require(!java.nio.file.Files.isSymbolicLink(audio.audio.toPath()) && audio.audio.isFile && audio.audio.length() == audio.bytes)
            }
            val endpoint = if (audio == null) "request" else "voice"
            val connection = connection("${config.receiverUrl}/v1/phone-control/$endpoint", config.receiverIdentitySha256).apply {
                if (audio == null) readTimeout = CONNECT_TIMEOUT_MS
                requestMethod = if (audio == null) "POST" else "PUT"
                doOutput = true
                setRequestProperty("Authorization", "Bearer ${config.credential}")
                setRequestProperty("Content-Type", if (audio == null) "application/json" else "audio/mp4")
                if (audio == null) setFixedLengthStreamingMode(bytes.size) else {
                    setRequestProperty("X-Louiselm-Voice-Request", String(bytes, Charsets.UTF_8))
                    setFixedLengthStreamingMode(audio.bytes)
                }
            }
            try {
                if (!maySend()) return unavailable
                connection.outputStream.use { output ->
                    if (audio == null) {
                        if (!maySend()) return unavailable
                        output.write(bytes)
                    } else FileInputStream(audio.audio).use { input ->
                        val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
                        var sent = 0L
                        while (true) {
                            if (!maySend()) return unavailable
                            val count = input.read(buffer)
                            if (count < 0) break
                            sent += count
                            require(sent <= audio.bytes)
                            output.write(buffer, 0, count)
                        }
                        require(sent == audio.bytes)
                    }
                }
                if (!maySend()) return unavailable
                val status = connection.responseCode
                val stream = if (status in 200..299) connection.inputStream else connection.errorStream
                    ?: return unavailable
                val reply = parsePhoneVoiceJobResponse(readBoundedBytes(stream, 4096))
                if (status !in 200..299 && reply is PhoneVoiceJobResponse.Accepted)
                    PhoneVoiceJobResponse.Failure(PhoneControlOutcome.MALFORMED) else reply
            } finally {
                connection.disconnect()
            }
        } catch (_: IOException) {
            unavailable
        } catch (_: SecurityException) {
            unavailable
        } catch (_: IllegalArgumentException) {
            PhoneVoiceJobResponse.Failure(PhoneControlOutcome.MALFORMED)
        }
    }

    /** POST a closed phone-control message over the existing paired, pinned channel. */
    fun phoneControl(
        config: PairingConfig,
        endpoint: String,
        body: JSONObject,
        maySend: () -> Boolean,
    ): PhoneControlReply {
        var bodyWriteStarted = false
        fun failed(outcome: PhoneControlOutcome) =
            PhoneControlReply.Failure(outcome, notTransmitted = !bodyWriteStarted)
        return try {
            require(endpoint in PHONE_CONTROL_ENDPOINTS) { "invalid phone-control endpoint" }
            val bytes = body.toString().toByteArray(Charsets.UTF_8)
            require(bytes.size <= PHONE_CONTROL_MAX_RESPONSE) { "phone-control request too large" }
            if (!maySend()) return failed(PhoneControlOutcome.UNAVAILABLE)
            val connection = connection("${config.receiverUrl}/v1/phone-control/$endpoint", config.receiverIdentitySha256).apply {
                // Limit foreground reads on the shared worker. A write can span
                // several controller exchanges and must keep its own budget.
                val action = body.optJSONObject("request")?.optInt("action")
                if (action !in 3..11 && action != 13 && action != 14 && action != 51) readTimeout = CONNECT_TIMEOUT_MS
                requestMethod = "POST"
                doOutput = true
                setRequestProperty("Authorization", "Bearer ${config.credential}")
                setRequestProperty("Content-Type", "application/json")
                setFixedLengthStreamingMode(bytes.size)
            }
            try {
                if (!maySend()) return failed(PhoneControlOutcome.UNAVAILABLE)
                connection.outputStream.use { output ->
                    if (!maySend()) return failed(PhoneControlOutcome.UNAVAILABLE)
                    // Even a throwing write may have sent the signed body. Headers and TLS
                    // setup alone cannot expose an action identity or any signed payload.
                    bodyWriteStarted = true
                    output.write(bytes)
                }
                val status = connection.responseCode
                val stream = if (status in 200..299) connection.inputStream else connection.errorStream
                if (stream == null) return failed(PhoneControlOutcome.UNAVAILABLE)
                val reply = parsePhoneControlReply(readBoundedBytes(stream, PHONE_CONTROL_MAX_RESPONSE))
                if (status !in 200..299 && reply !is PhoneControlReply.Failure) {
                    PhoneControlReply.Failure(PhoneControlOutcome.MALFORMED)
                } else reply
            } finally {
                connection.disconnect()
            }
        } catch (_: IOException) {
            failed(PhoneControlOutcome.UNAVAILABLE).copy(transportFailure = true)
        } catch (_: SecurityException) {
            failed(PhoneControlOutcome.UNAVAILABLE)
        } catch (_: IllegalArgumentException) {
            failed(PhoneControlOutcome.MALFORMED)
        }
    }

    /** Only an exact, pinned answer can change the setup step. Older receivers and
     * transport failures leave the local status alone. Called on the network worker. */
    fun forgotten(config: PairingConfig): Boolean {
        if (!config.credential.matches(Regex("[a-f0-9]{64}"))) return false
        return try {
            val body = JSONObject().put("v", 1).put("device_id", config.deviceId).toString().toByteArray()
            val connection = connection("${config.receiverUrl}/v1/pairing-status", config.receiverIdentitySha256)
            try {
                connection.readTimeout = CONNECT_TIMEOUT_MS
                connection.requestMethod = "POST"
                connection.doOutput = true
                connection.useCaches = false
                connection.setRequestProperty("Authorization", "Bearer ${config.credential}")
                connection.setRequestProperty("Content-Type", "application/json")
                connection.setFixedLengthStreamingMode(body.size)
                connection.outputStream.use { it.write(body) }
                connection.responseCode == 200 &&
                    readBoundedBytes(connection.inputStream, 64).contentEquals("unknown_pairing".toByteArray())
            } finally {
                connection.disconnect()
            }
        } catch (_: IOException) {
            false
        } catch (_: SecurityException) {
            false
        } catch (_: IllegalArgumentException) {
            false
        }
    }

    /** Check the pinned identity and interface before anything can change on either side. */
    fun verifyEndpoint(receiverUrl: String, receiverIdentitySha256: String) {
        val connection = connection("${receiverUrl.trimEnd('/')}/v1/health", receiverIdentitySha256).apply {
            requestMethod = "GET"
            readTimeout = CONNECT_TIMEOUT_MS
        }
        val status = connection.responseCode
        if (status !in 200..299) {
            connection.disconnect()
            throw IOException("receiver health check failed ($status)")
        }
        val response = JSONObject(readBounded(connection))
        connection.disconnect()
        val reportedIdentity = response.getString("receiver_identity_sha256").lowercase()
        val expected = decodeSha256(receiverIdentitySha256)
            ?: throw SecurityException("receiver identity is invalid")
        val reported = decodeSha256(reportedIdentity)
            ?: throw SecurityException("receiver health identity is invalid")
        if (response.getString("status") != "ok" || !MessageDigest.isEqual(expected, reported)) {
            throw SecurityException("receiver health identity does not match pairing")
        }
        // Package versions may differ. Receivers older than this field cannot be supported.
        val offered = response.optJSONObject("service")?.optJSONObject("interfaces")?.opt("receiver") as? Int ?: 0
        if (offered != RECEIVER_INTERFACE) throw UnsupportedReceiver(receiverTooOld = offered < RECEIVER_INTERFACE)
    }

    /** Returns the reason not to upload now, or null. */
    fun receiverProblem(config: PairingConfig): UploadAttempt? = try {
        verifyEndpoint(config.receiverUrl, config.receiverIdentitySha256)
        null
    } catch (error: IOException) {
        uploadFailure(error)
    } catch (_: SecurityException) {
        UploadAttempt.OperatorAction("receiver identity does not match pairing")
    } catch (_: JSONException) {
        UploadAttempt.OperatorAction("receiver sent an unreadable health reply")
    } catch (_: IllegalArgumentException) {
        UploadAttempt.OperatorAction("receiver sent an unreadable health reply")
    }

    private fun uploadFailure(error: IOException): UploadAttempt = when {
        error !is SSLHandshakeException -> UploadAttempt.Retry("receiver is unreachable")
        hasCertificateCause(error) -> UploadAttempt.OperatorAction("receiver identity does not match pairing")
        else -> UploadAttempt.Retry("secure connection failed")
    }

    /** Fetch opaque delivery references only. Never fetch an inbox or open a read period here. */
    fun wakeReferences(config: PairingConfig, generation: Long): PhoneControlResult<List<WakeReference>> {
        return try {
            val body = JSONObject().put("v", 1).put("generation", generation).toString().toByteArray()
            val connection = connection("${config.receiverUrl}/v1/attention/wake", config.receiverIdentitySha256)
            try {
                connection.requestMethod = "POST"
                connection.doOutput = true
                connection.setRequestProperty("Authorization", "Bearer ${config.credential}")
                connection.setRequestProperty("Content-Type", "application/json")
                connection.setFixedLengthStreamingMode(body.size)
                connection.outputStream.use { it.write(body) }
                when (connection.responseCode) {
                    200 -> {
                        val rows = parseWakeReferences(readBoundedBytes(connection.inputStream, 8192), generation)
                            ?: return PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED)
                        PhoneControlResult.Value(rows)
                    }
                    401, 403 -> PhoneControlResult.Failure(PhoneControlOutcome.REVOKED)
                    408, 429, in 500..599 -> PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
                    else -> PhoneControlResult.Failure(PhoneControlOutcome.UNSUPPORTED)
                }
            } finally {
                connection.disconnect()
            }
        } catch (error: SSLHandshakeException) {
            PhoneControlResult.Failure(if (hasCertificateCause(error)) PhoneControlOutcome.UNAUTHENTICATED
                else PhoneControlOutcome.UNAVAILABLE)
        } catch (_: IllegalArgumentException) {
            PhoneControlResult.Failure(PhoneControlOutcome.MALFORMED)
        } catch (_: IOException) {
            PhoneControlResult.Failure(PhoneControlOutcome.UNAVAILABLE)
        } catch (_: SecurityException) {
            PhoneControlResult.Failure(PhoneControlOutcome.UNAUTHENTICATED)
        }
    }

    /** Ask the laptop for its operator's Firebase client settings for this exact app package. */
    fun firebaseSettings(config: PairingConfig, packageName: String): FirebaseReply = try {
        val connection = connection("${config.receiverUrl}/v1/attention/app/$packageName", config.receiverIdentitySha256).apply {
            requestMethod = "GET"
            readTimeout = CONNECT_TIMEOUT_MS
            setRequestProperty("Authorization", "Bearer ${config.credential}")
        }
        try {
            when (val status = connection.responseCode) {
                200 -> FirebaseReply.Settings(FirebaseSettings.parse(readBounded(connection)))
                404 -> FirebaseReply.Missing
                408, 429, in 500..599 -> FirebaseReply.Failed(UploadAttempt.Retry("receiver is temporarily unavailable ($status)"))
                else -> FirebaseReply.Failed(UploadAttempt.OperatorAction("receiver refused notification settings ($status)"))
            }
        } finally {
            connection.disconnect()
        }
    } catch (error: IOException) {
        FirebaseReply.Failed(uploadFailure(error))
    } catch (_: SecurityException) {
        FirebaseReply.Failed(UploadAttempt.OperatorAction("receiver security configuration is invalid"))
    } catch (_: JSONException) {
        FirebaseReply.Failed(UploadAttempt.OperatorAction("receiver notification settings are invalid"))
    } catch (_: IllegalArgumentException) {
        FirebaseReply.Failed(UploadAttempt.OperatorAction("receiver notification settings are invalid"))
    }

    /** Register only through the paired receiver; the FID never carries Session content. */
    fun registerAttentionInstallation(config: PairingConfig, fid: String): UploadAttempt = try {
        val body = attentionInstallationBody(fid)
        val connection = connection("${config.receiverUrl}/v1/attention/installation", config.receiverIdentitySha256).apply {
            requestMethod = "PUT"
            readTimeout = CONNECT_TIMEOUT_MS
            doOutput = true
            setRequestProperty("Authorization", "Bearer ${config.credential}")
            setRequestProperty("Content-Type", "application/json")
            setFixedLengthStreamingMode(body.size)
        }
        try {
            connection.outputStream.use { it.write(body) }
            when (val status = connection.responseCode) {
                204 -> UploadAttempt.Success
                408, 429, in 500..599 -> UploadAttempt.Retry("receiver is temporarily unavailable ($status)")
                else -> UploadAttempt.OperatorAction("receiver rejected notification registration ($status)")
            }
        } finally {
            connection.disconnect()
        }
    } catch (error: SSLHandshakeException) {
        if (hasCertificateCause(error)) {
            UploadAttempt.OperatorAction("receiver identity does not match pairing")
        } else {
            UploadAttempt.Retry("secure connection failed")
        }
    } catch (_: IOException) {
        UploadAttempt.Retry("receiver is unreachable")
    } catch (_: SecurityException) {
        UploadAttempt.OperatorAction("receiver security configuration is invalid")
    } catch (_: IllegalArgumentException) {
        UploadAttempt.OperatorAction("notification installation ID is invalid")
    }

    fun pair(offer: PairingOffer, deviceName: String): PairingConfig {
        verifyEndpoint(offer.receiverUrl, offer.receiverIdentitySha256)
        val body = JSONObject()
            .put("token", offer.token)
            .put("device_name", deviceName.take(80))
            .toString()
            .toByteArray(Charsets.UTF_8)
        val connection = connection("${offer.receiverUrl}/v1/pair", offer.receiverIdentitySha256).apply {
            requestMethod = "POST"
            doOutput = true
            setRequestProperty("Content-Type", "application/json")
            setFixedLengthStreamingMode(body.size)
        }
        connection.outputStream.use { it.write(body) }
        val status = connection.responseCode
        if (status !in 200..299) {
            connection.disconnect()
            throw IOException("pairing was rejected by the receiver ($status)")
        }
        val response = JSONObject(readBounded(connection))
        connection.disconnect()
        return PairingConfig(
            receiverUrl = offer.receiverUrl,
            receiverIdentitySha256 = offer.receiverIdentitySha256,
            deviceId = response.getString("device_id"),
            credential = response.getString("credential"),
        )
    }

    fun upload(config: PairingConfig, record: CaptureRecord): CaptureUpload {
        // A Content-Length rejection can interrupt the streaming PUT before we see the 413.
        if (record.bytes > MAX_CAPTURE_BYTES) return CaptureUpload.TooLarge
        return putCapture(config, record)
    }

    private fun putCapture(config: PairingConfig, record: CaptureRecord): CaptureUpload = try {
        val connection = connection(
            "${config.receiverUrl}/v1/captures/${record.id}",
            config.receiverIdentitySha256,
        ).apply {
            requestMethod = "PUT"
            doOutput = true
            setRequestProperty("Authorization", "Bearer ${config.credential}")
            setRequestProperty("Content-Type", record.mimeType)
            setRequestProperty("X-Louiselm-Source", "android")
            setRequestProperty("X-Louiselm-Recorded-At-Ms", record.recordedAtMs.toString())
            setRequestProperty("X-Louiselm-Duration-Ms", record.durationMs.toString())
            setRequestProperty("X-Louiselm-Sha256", record.sha256)
            setFixedLengthStreamingMode(record.bytes)
        }
        val status = try {
            FileInputStream(record.audio).use { input ->
                connection.outputStream.use { output -> input.copyTo(output) }
            }
            connection.responseCode
        } finally {
            connection.disconnect()
        }
        when (uploadDisposition(status)) {
            UploadDisposition.SUCCESS -> UploadAttempt.Success
            UploadDisposition.TOO_LARGE -> CaptureUpload.TooLarge
            UploadDisposition.RETRY -> UploadAttempt.Retry("receiver is temporarily unavailable ($status)")
            UploadDisposition.OPERATOR_ACTION -> UploadAttempt.OperatorAction("receiver rejected capture ($status)")
        }
    } catch (error: IOException) {
        uploadFailure(error)
    } catch (_: SecurityException) {
        UploadAttempt.OperatorAction("receiver security configuration is invalid")
    }

    private fun connection(value: String, receiverIdentitySha256: String): HttpsURLConnection {
        val pin = decodeSha256(receiverIdentitySha256) ?: throw SecurityException("receiver identity is invalid")
        val trustManager = PinnedTrustManager(pin)
        val context = SSLContext.getInstance("TLS").apply {
            init(null, arrayOf<TrustManager>(trustManager), SecureRandom())
        }
        val url = URL(value)
        require(url.protocol == "https") { "receiver URL must use HTTPS" }
        return (url.openConnection() as HttpsURLConnection).apply {
            connectTimeout = CONNECT_TIMEOUT_MS
            readTimeout = READ_TIMEOUT_MS
            instanceFollowRedirects = false
            sslSocketFactory = context.socketFactory
            hostnameVerifier = HostnameVerifier { _, session ->
                val certificate = runCatching { session.peerCertificates.firstOrNull() as? X509Certificate }.getOrNull()
                certificate != null && matchesReceiverIdentity(pin, certificate.publicKey.encoded)
            }
        }
    }

    private fun readBounded(connection: HttpsURLConnection): String =
        String(readBoundedBytes(connection.inputStream, MAX_RESPONSE_BYTES), Charsets.UTF_8)

    private fun readBoundedBytes(input: InputStream, limit: Int): ByteArray {
        val output = ByteArrayOutputStream()
        input.use {
            val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
            while (true) {
                val read = it.read(buffer)
                if (read < 0) break
                require(output.size() + read <= limit) { "receiver response is too large" }
                output.write(buffer, 0, read)
            }
        }
        return output.toByteArray()
    }

    fun hasCertificateCause(error: Throwable): Boolean {
        var current: Throwable? = error
        while (current != null) {
            if (current is CertificateException) return true
            current = current.cause
        }
        return false
    }

    // The QR authorizes the exact SPKI, including self-signed receivers. Check
    // certificate validity and pin equality; public CA trust is not this authority.
    @SuppressLint("CustomX509TrustManager")
    private class PinnedTrustManager(private val pin: ByteArray) : X509TrustManager {
        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
            val certificate = chain?.firstOrNull() ?: throw CertificateException("receiver sent no certificate")
            certificate.checkValidity()
            if (!matchesReceiverIdentity(pin, certificate.publicKey.encoded)) {
                throw CertificateException("receiver identity mismatch")
            }
        }

        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {
            throw CertificateException("client certificates are not accepted")
        }

        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
    }

    // capture-service/src/compatibility.rs Interfaces.receiver
    internal const val RECEIVER_INTERFACE = 2
    private const val CONNECT_TIMEOUT_MS = 10_000
    private const val READ_TIMEOUT_MS = 180_000
    private const val MAX_RESPONSE_BYTES = 64 * 1024
    private const val PHONE_CONTROL_MAX_RESPONSE = 256 * 1024
    private val PHONE_CONTROL_ENDPOINTS = setOf("enrollment/offer", "enrollment/submit", "enrollment/status", "challenge", "unlock", "end", "request")
}

internal fun matchesReceiverIdentity(expectedSha256: ByteArray, publicKeyEncoded: ByteArray): Boolean =
    MessageDigest.isEqual(
        expectedSha256,
        MessageDigest.getInstance("SHA-256").digest(publicKeyEncoded),
    )

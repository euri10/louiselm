package dev.louiselm.capture

import android.content.Context
import android.media.MediaRecorder
import org.json.JSONException
import java.io.File
import java.io.IOException

/** Start the app's AAC recorder; its caller owns stopping and releasing it. */
@Suppress("DEPRECATION")
internal fun startCaptureRecorder(file: File): MediaRecorder {
    val recorder = MediaRecorder()
    try {
        recorder.setAudioSource(MediaRecorder.AudioSource.MIC)
        recorder.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
        recorder.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
        recorder.setAudioSamplingRate(44_100)
        recorder.setAudioEncodingBitRate(128_000)
        recorder.setOutputFile(file.absolutePath)
        recorder.prepare()
        recorder.start()
        return recorder
    } catch (error: RuntimeException) {
        recorder.release()
        throw error
    } catch (error: IOException) {
        recorder.release()
        throw error
    }
}

/**
 * Publish a stopped recording on the background executor and schedule its upload.
 * Storage failures leave the original available for recovery. An unreadable pairing
 * leaves it unowned, with the credential error surfaced by the queue status read.
 */
internal fun saveRecording(app: Context, pending: PendingRecording, durationMs: Long): Result<CaptureRecord> {
    val receiver = try {
        PairingStore(app).load()?.receiverIdentitySha256
    } catch (_: SecurityException) {
        null
    } catch (_: IllegalArgumentException) {
        null
    } catch (_: JSONException) {
        null
    }
    val record = try {
        CaptureStore(app).complete(pending, durationMs, receiver)
    } catch (error: IOException) {
        return Result.failure(error)
    } catch (error: RuntimeException) {
        return Result.failure(error)
    } catch (error: JSONException) {
        return Result.failure(error)
    }
    if (receiver != null && hasReceiverNetworkAccess(app)) {
        UploadWorker.enqueue(app, replaceExisting = true)
    }
    return Result.success(record)
}

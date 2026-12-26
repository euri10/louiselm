package dev.louiselm.capture

import android.util.Size
import androidx.camera.core.CameraSelector
import androidx.camera.core.ExperimentalGetImage
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import com.google.mlkit.vision.barcode.BarcodeScanner
import com.google.mlkit.vision.barcode.BarcodeScannerOptions
import com.google.mlkit.vision.barcode.BarcodeScanning
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.common.InputImage
import java.util.concurrent.ExecutionException

/** One main-thread scan. Destroying its lifecycle unbinds only this preview and
 * analyzer. ML Kit owns the current image until its asynchronous read finishes. */
internal class LiveQrCamera : LifecycleOwner, AutoCloseable {
    override val lifecycle = LifecycleRegistry(this)
    private var scanner: BarcodeScanner? = null
    private var deliver: ((List<String>?) -> Unit)? = null

    /** Reports decoded QR values on the main thread, or null on camera failure. */
    fun start(preview: PreviewView, result: (List<String>?) -> Unit) {
        deliver = result
        lifecycle.currentState = Lifecycle.State.STARTED
        val main = preview.context.mainExecutor
        val provider = try {
            ProcessCameraProvider.getInstance(preview.context)
        } catch (_: IllegalStateException) {
            result(null)
            return
        }
        provider.addListener({
            if (deliver == null) return@addListener
            try {
                val camera = provider.get() // The completion listener only runs once ready.
                val view = Preview.Builder().build()
                view.surfaceProvider = preview.surfaceProvider
                val resolution = ResolutionStrategy(Size(1280, 960),
                    ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER)
                val analysis = ImageAnalysis.Builder()
                    .setResolutionSelector(ResolutionSelector.Builder().setResolutionStrategy(resolution).build())
                    .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                    .build()
                scanner = BarcodeScanning.getClient(BarcodeScannerOptions.Builder()
                    .setBarcodeFormats(Barcode.FORMAT_QR_CODE).build())
                analysis.setAnalyzer(main, ::analyze)
                val bound = camera.bindToLifecycle(this, CameraSelector.DEFAULT_BACK_CAMERA, view, analysis)
                bound.cameraInfo.cameraState.observe(this) { state ->
                    if (state.error != null) deliver?.invoke(null)
                }
            } catch (_: ExecutionException) {
                deliver?.invoke(null)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                deliver?.invoke(null)
            } catch (_: RuntimeException) {
                deliver?.invoke(null)
            }
        }, main)
    }

    @androidx.annotation.OptIn(ExperimentalGetImage::class)
    private fun analyze(frame: ImageProxy) {
        val decoder = scanner
        val image = if (decoder == null) null else frame.image
        if (image == null || decoder == null) {
            frame.close()
            return
        }
        try {
            val input = InputImage.fromMediaImage(image, frame.imageInfo.rotationDegrees)
            decoder.process(input).addOnCompleteListener { task ->
                frame.close()
                if (!task.isSuccessful) deliver?.invoke(null)
                else if (task.result.isNotEmpty()) deliver?.invoke(task.result.map { it.rawValue.orEmpty() })
            }
        } catch (_: RuntimeException) {
            frame.close()
            deliver?.invoke(null)
        }
    }

    override fun close() {
        deliver = null
        lifecycle.currentState = Lifecycle.State.DESTROYED
        scanner?.close()
        scanner = null
    }
}

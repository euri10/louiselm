package dev.louiselm.capture

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import java.io.File

/** Optional local gallery from the actual Views, using only the synthetic fixtures. */
internal fun PhoneControlActivity.savedPicture(name: String, dialog: View? = null, bottom: Boolean = false) {
    val directory = System.getenv("LOUISELM_SAVED_GALLERY") ?: return
    val root = findViewById<android.view.ViewGroup>(android.R.id.content).getChildAt(0)
    val width = resources.configuration.screenWidthDp
    val height = if (width <= 320) 640 else 860
    val scale = resources.configuration.fontScale
    val folder = File(directory, "$width-${(100 * scale).toInt()}")
    check(folder.isDirectory || folder.mkdirs())
    val w = root.dp(width)
    val h = root.dp(height)
    val area = (root as android.view.ViewGroup).getChildAt(0)
    area.pad(0, 30, 0, 24)
    fun layout() {
        root.measure(View.MeasureSpec.makeMeasureSpec(w, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(h, View.MeasureSpec.EXACTLY))
        root.layout(0, 0, w, h)
    }
    layout()
    layout()
    if (bottom) scroll.scrollTo(0, scroll.getChildAt(0).height)
    val bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
    val canvas = Canvas(bitmap)
    root.draw(canvas)
    if (dialog != null) {
        dialog.measure(View.MeasureSpec.makeMeasureSpec(w, View.MeasureSpec.AT_MOST),
            View.MeasureSpec.makeMeasureSpec(h, View.MeasureSpec.AT_MOST))
        dialog.layout(0, 0, dialog.measuredWidth, dialog.measuredHeight)
        canvas.drawColor(0x66000000)
        canvas.translate((w - dialog.width) / 2f, (h - dialog.height) / 2f)
        dialog.draw(canvas)
    }
    File(folder, "$name.png").outputStream().use { check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, it)) }
    bitmap.recycle()
}

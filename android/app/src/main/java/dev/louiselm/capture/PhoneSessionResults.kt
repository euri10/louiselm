package dev.louiselm.capture

import android.view.Gravity
import android.view.View
import android.view.accessibility.AccessibilityManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.view.isVisible

/** Main-thread feedback for one visit to Sessions. Dismissal never changes action evidence. */
internal class PhoneSessionResults(private val activity: PhoneControlActivity) {
    private val night = activity.resources.configuration.isNightModeActive
    private val message = TextView(activity).apply {
        accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        label(17, bold = true, ink = if (night) PAPER else INK)
        pad(16, 12, 4)
    }
    // A long Session name must leave room for the list and the recording controls.
    private val viewport = object : ScrollView(activity) {
        override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
            val limit = resources.displayMetrics.heightPixels / 3
            super.onMeasure(widthMeasureSpec, MeasureSpec.makeMeasureSpec(
                minOf(limit, MeasureSpec.getSize(heightMeasureSpec)), MeasureSpec.AT_MOST))
        }
    }.apply { addView(message) }

    val bar = LinearLayout(activity).apply {
        visibility = View.GONE
        gravity = Gravity.CENTER_VERTICAL
        isBaselineAligned = false
        background = shape(if (night) INK else PALE, 18)
        layoutParams = LinearLayout.LayoutParams(-1, -2).apply { setMargins(dp(16), 0, dp(16), 0) }
        addView(viewport, LinearLayout.LayoutParams(0, -2, 1f))
        addView(Button(activity).apply {
            tool(R.string.session_dismiss_message, R.drawable.ic_close)
            if (night) buttonGlyph(R.drawable.ic_close, replaceLabel = true, ink = PAPER)
            setOnClickListener { dismiss() }
        }, dp(48), dp(48))
    }

    // New results take the front. Dismissing one reveals any earlier unresolved result.
    private val messages = linkedMapOf<String?, String>()
    private var success: String? = null
    private val timeout = Runnable { dismiss() }

    fun show(text: String, operation: String? = null, completed: Boolean = false) {
        activity.handler.removeCallbacks(timeout)
        success?.let { messages.remove(it) }
        success = null
        messages.remove(operation)
        messages[operation] = text
        render()
        if (completed) {
            success = operation
            val manager = activity.getSystemService(AccessibilityManager::class.java)
            val delay = manager.getRecommendedTimeoutMillis(5_000,
                AccessibilityManager.FLAG_CONTENT_TEXT or AccessibilityManager.FLAG_CONTENT_CONTROLS)
            activity.handler.postDelayed(timeout, delay.toLong())
        }
    }

    private fun dismiss() {
        activity.handler.removeCallbacks(timeout)
        success = null
        if (messages.isNotEmpty()) messages.remove(messages.keys.last())
        render()
    }

    fun clear() {
        activity.handler.removeCallbacks(timeout)
        success = null
        messages.clear()
        render()
    }

    fun available() = activity.foreground && activity.deviceUsable() &&
        activity.sessionScreen.browsePage?.state in setOf(PhoneListState.CURRENT, PhoneListState.UNCHECKED)

    fun render() {
        val text = messages.values.lastOrNull()
        bar.isVisible = text != null && available()
        if (message.text != text.orEmpty()) {
            viewport.scrollTo(0, 0)
            message.text = text.orEmpty()
        }
    }
}

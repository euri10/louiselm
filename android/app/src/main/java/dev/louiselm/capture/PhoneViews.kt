package dev.louiselm.capture

import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.graphics.drawable.RotateDrawable
import android.graphics.drawable.StateListDrawable
import android.graphics.Rect
import android.text.SpannableString
import android.text.method.TransformationMethod
import android.text.style.ImageSpan
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.isEmpty
import kotlin.math.roundToInt

internal const val INK = 0x17202A
internal const val MUTED = 0x434C55
internal const val PAPER = 0xFCFCFC
internal const val PALE = 0xEDF0F3

internal fun View.dp(value: Int) = (value * resources.displayMetrics.density).roundToInt()

internal fun View.pad(x: Int, top: Int, right: Int = x, bottom: Int = top) {
    setPaddingRelative(dp(x), dp(top), dp(right), dp(bottom))
}

internal fun View.shape(fill: Int, radius: Int, stroke: Int? = null) = GradientDrawable().apply {
    setColor(Color.BLACK or fill)
    cornerRadius = dp(radius).toFloat()
    if (stroke != null) setStroke(dp(1), Color.BLACK or stroke)
}

internal fun View.queueWarning() = shape(0xFFF8E8, 20).apply { setStroke(dp(2), 0xffb26a00.toInt()) }

internal fun TextView.warnAboutQueue() {
    label(15, ink = 0x7A4800)
    background = queueWarning()
    pad(16, 10)
    accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
}

internal fun View.messageBox() = shape(0xFFFFFF, 18).apply { setStroke(dp(2), Color.BLACK or INK) }

internal fun TextView.label(size: Int, bold: Boolean = false, ink: Int = INK) {
    textSize = size.toFloat()
    includeFontPadding = false
    typeface = if (bold) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
    setLineSpacing(0f, 1.10f)
    setTextColor(Color.BLACK or ink)
}

internal fun Button.pill(outline: Boolean = false) {
    label(if (outline) 17 else 18, true)
    val enabled = intArrayOf(android.R.attr.state_enabled)
    setTextColor(ColorStateList(arrayOf(enabled, intArrayOf()), intArrayOf(
        if (outline) Color.BLACK or INK else Color.WHITE, Color.BLACK or MUTED)))
    background = RippleDrawable(ColorStateList.valueOf(0x337F8994), StateListDrawable().apply {
        addState(enabled, if (outline) shape(PAPER, 32, 0x78838D) else shape(INK, 32))
        addState(intArrayOf(), shape(0xE2E6EA, 32))
    }, null)
    gravity = Gravity.CENTER
    minHeight = dp(if (outline) 52 else 58)
    pad(16, 10)
}

/** A passive refresh must not rewrite a button or repeat its live announcement. */
internal fun Button.removalLabel(removing: Boolean, idle: Int) {
    val label = context.getString(if (removing) R.string.saved_removing else idle)
    accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
    if (text.toString() != label) text = label
}

/** The span replaces the visual label only. Keep the full name for accessibility. */
internal fun Button.tool(label: Int, icon: Int) {
    val name = context.getString(label)
    contentDescription = name
    text = name
    tooltipText = name
    buttonGlyph(icon, replaceLabel = true)
    minHeight = dp(48)
    minimumHeight = dp(48)
    includeFontPadding = false
    background = RippleDrawable(ColorStateList.valueOf(0x2017202A), null, shape(PAPER, 24))
    pad(0, 0)
    gravity = Gravity.CENTER
}

/** Center the icon and label as one unit, including on a full-width button. */
internal fun Button.buttonGlyph(icon: Int, replaceLabel: Boolean = false, ink: Int = INK) {
    val glyph = requireNotNull(androidx.core.content.ContextCompat.getDrawable(context, icon))
    glyph.setTint(Color.BLACK or ink)
    glyph.setBounds(0, 0, dp(24), dp(24))
    transformationMethod = object : TransformationMethod {
        override fun getTransformation(source: CharSequence, view: View): CharSequence {
            val value = if (replaceLabel) source else "\uFFFC  $source"
            return SpannableString(value).apply {
                setSpan(ImageSpan(glyph, ImageSpan.ALIGN_CENTER), 0, if (replaceLabel) length else 1, 0)
            }
        }

        override fun onFocusChanged(view: View, source: CharSequence, focused: Boolean, direction: Int, rect: Rect?) = Unit
    }

}

internal fun Button.menuRow(icon: Int, destructive: Boolean = false) {
    val ink = if (destructive) 0xA41025 else INK
    label(18, ink = ink)
    minHeight = dp(58)
    gravity = Gravity.START or Gravity.CENTER_VERTICAL
    background = RippleDrawable(ColorStateList.valueOf(0x2017202A), null, shape(PAPER, 18))
    setCompoundDrawablesRelativeWithIntrinsicBounds(icon, 0, 0, 0)
    androidx.core.widget.TextViewCompat.setCompoundDrawableTintList(this, ColorStateList.valueOf(Color.BLACK or ink))
    compoundDrawablePadding = dp(18)
    pad(10, 10)
}

internal fun View.settingsRow(first: Boolean = true, last: Boolean = true) {
    val r = dp(20).toFloat()
    val top = if (first) r else 0f
    val bottom = if (last) r else 0f
    background = shape(PALE, 0).apply {
        cornerRadii = floatArrayOf(top, top, top, top, bottom, bottom, bottom, bottom)
    }
    minimumHeight = dp(72)
    pad(16, 11)
}

internal fun LinearLayout.section(title: Int) {
    addView(TextView(context).apply {
        setText(title)
        label(17, true, MUTED)
        isAccessibilityHeading = true
        pad(6, 22, 6, 10)
    })
}

internal fun TextView.placeholder(icon: Int) {
    val glyph = requireNotNull(androidx.core.content.ContextCompat.getDrawable(context, icon))
    glyph.setTint(Color.BLACK or MUTED)
    val badge = android.graphics.drawable.LayerDrawable(arrayOf(shape(PALE, 34), glyph))
    badge.setLayerInset(1, dp(23), dp(23), dp(23), dp(23))
    badge.setBounds(0, 0, dp(90), dp(90))
    setCompoundDrawables(null, badge, null, null)
    compoundDrawablePadding = dp(26)
    label(26, true)
    gravity = Gravity.CENTER
    pad(8, 12)
}

/** Say when a confirmed usage limit ends. Without a reset time, promise nothing. */
internal fun usageLimitText(context: Context, resetsAt: Long?, now: Long = System.currentTimeMillis() / 1000): String {
    if (resetsAt == null) return context.getString(R.string.phone_session_limit)
    val minutes = (resetsAt - now + 59) / 60
    if (minutes <= 0) return context.getString(R.string.phone_session_limit_over)
    val hours = (minutes + 59) / 60
    val time = when {
        minutes < 60 -> context.getString(R.string.phone_limit_minutes, minutes)
        minutes < 24 * 60 -> context.getString(R.string.phone_limit_hours, minutes / 60, minutes % 60)
        else -> context.getString(R.string.phone_limit_days, hours / 24, hours % 24)
    }
    return context.getString(R.string.phone_session_limit_reset, time)
}

/** Keep the time left correct while an unchanged Session stays on the screen. */
internal fun TextView.showUsageLimit(resetsAt: Long?) {
    text = usageLimitText(context, resetsAt)
    if (resetsAt == null) return
    val update = object : Runnable {
        override fun run() {
            val latest = usageLimitText(context, resetsAt)
            if (text.toString() != latest) text = latest
            postDelayed(this, 30_000)
        }
    }
    addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
        override fun onViewAttachedToWindow(view: View) { postDelayed(update, 30_000) }
        override fun onViewDetachedFromWindow(view: View) { removeCallbacks(update) }
    })
}

/** Build long output only on first expansion. The caller owns the expansion state. */
internal fun LinearLayout.disclosure(
    title: String, expanded: Boolean, changed: (Boolean) -> Unit, populate: (LinearLayout) -> Unit,
): Button {
    val details = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        pad(16, 0, 0, 4)
    }
    val toggle = Button(context).apply {
        label(16, ink = MUTED)
        isAllCaps = false
        minHeight = dp(48)
        gravity = Gravity.START or Gravity.CENTER_VERTICAL
        background = RippleDrawable(ColorStateList.valueOf(0x2017202A), null, shape(PAPER, 12))
        pad(4, 8)
        text = title
    }
    fun show(open: Boolean) {
        if (open && details.isEmpty()) populate(details)
        details.visibility = if (open) View.VISIBLE else View.GONE
        toggle.contentDescription = context.getString(if (open) R.string.phone_hide_row else R.string.phone_show_row, title)
        toggle.stateDescription = context.getString(if (open) R.string.phone_tools_expanded else R.string.phone_tools_collapsed)
        val arrow = RotateDrawable().apply {
            drawable = androidx.core.content.ContextCompat.getDrawable(context, R.drawable.ic_disclosure)
            fromDegrees = 0f
            toDegrees = 90f
            level = if (open) 10000 else 0
        }
        toggle.setCompoundDrawablesRelativeWithIntrinsicBounds(arrow, null, null, null)
        toggle.compoundDrawablePadding = dp(8)
    }
    addView(toggle)
    addView(details)
    show(expanded)
    toggle.setOnClickListener {
        val opening = details.visibility != View.VISIBLE
        show(opening)
        changed(opening)
    }
    return toggle
}

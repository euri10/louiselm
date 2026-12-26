package dev.louiselm.capture

import android.graphics.Color
import android.graphics.Typeface
import android.text.SpannableStringBuilder
import android.text.style.ForegroundColorSpan
import android.text.style.RelativeSizeSpan
import android.text.style.StyleSpan
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView

/** One sheet for the review and its pickers. Only the body scrolls. */
internal class PhoneSelectionSheet(private val activity: PhoneControlActivity) {
    private val body = LinearLayout(activity).apply {
        orientation = LinearLayout.VERTICAL
        pad(22, 13, 22, 0)
    }
    private val footer = LinearLayout(activity).apply {
        orientation = LinearLayout.VERTICAL
        pad(22, 12, 22, 20)
    }
    private val notice = TextView(activity).apply {
        label(16, ink = MUTED)
        gravity = Gravity.CENTER
        accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        pad(8, 14)
    }
    private val create = Button(activity).apply {
        setText(R.string.phone_selection_create)
        pill()
    }
    private val open = Button(activity).apply {
        setText(R.string.phone_selection_open_created)
        pill(outline = true)
    }

    init {
        footer.addView(create, -1, -2)
        activity.showSheet(body, footer)
    }

    fun begin(title: Int, back: (() -> Unit)? = null) {
        body.removeAllViews()
        body.addView(View(activity).apply {
            background = shape(0xBCC3CA, 2)
        }, LinearLayout.LayoutParams(body.dp(40), body.dp(4)).apply {
            gravity = Gravity.CENTER_HORIZONTAL
            bottomMargin = body.dp(14)
        })
        val heading = TextView(activity).apply {
            setText(title)
            label(24, true)
            letterSpacing = -0.02f
            isAccessibilityHeading = true
            isFocusable = true
            setDefaultFocusHighlightEnabled(false)
            pad(2, 4)
        }
        val header = LinearLayout(activity).apply {
            gravity = Gravity.CENTER_VERTICAL
            if (back != null) addView(Button(activity).apply {
                tool(R.string.phone_selection_back, R.drawable.ic_back)
                setOnClickListener { back() }
            }, dp(48), dp(48))
            addView(heading, LinearLayout.LayoutParams(0, -2, 1f))
            pad(0, 0, 0, 12)
        }
        body.addView(header, -1, -2)
        footer.visibility = View.GONE
        (body.parent as ScrollView).scrollTo(0, 0)
        heading.requestFocusFromTouch()
    }

    fun row(title: String, note: String? = null, folder: String? = null, selected: Boolean? = null,
        action: (() -> Unit)? = null): Button {
        val button = Button(activity).apply {
            settingsRow()
            label(18, bold = note == null)
            isAllCaps = false
            gravity = Gravity.START or Gravity.CENTER_VERTICAL
            val name = if (folder == null) title else activity.getString(R.string.phone_selection_folder, title, folder)
            val spoken = if (folder == null) title else activity.getString(R.string.setup_row, title, folder)
            contentDescription = if (note == null) spoken else activity.getString(R.string.setup_row, spoken, note)
            text = if (note == null) name else SpannableStringBuilder(name).apply {
                setSpan(StyleSpan(Typeface.BOLD), 0, name.length, 0)
                append("\n")
                val start = length
                append(note)
                setSpan(ForegroundColorSpan(Color.BLACK or MUTED), start, length, 0)
                setSpan(RelativeSizeSpan(16f / 18), start, length, 0)
            }
            val icon = when (selected) {
                null -> R.drawable.ic_disclosure
                true -> R.drawable.ic_session_idle
                false -> 0
            }
            setCompoundDrawablesRelativeWithIntrinsicBounds(0, 0, icon, 0)
            compoundDrawablePadding = dp(8)
            if (selected == true) stateDescription = activity.getString(R.string.phone_selection_selected)
            isEnabled = action != null
            setOnClickListener { if (isEnabled && isShown && parent === body && !activity.busy) action?.invoke() }
        }
        body.addView(button, LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = body.dp(8) })
        return button
    }

    fun finish(showCreate: Boolean) {
        body.addView(notice, -1, -2)
        notice.visibility = View.GONE
        body.addView(open, -1, -2)
        open.visibility = View.GONE
        footer.visibility = if (showCreate) View.VISIBLE else View.GONE
    }

    fun primary(label: Int, enabled: Boolean, action: () -> Unit) {
        if (create.text != activity.getString(label)) create.setText(label)
        create.isEnabled = enabled && !activity.busy
        create.setOnClickListener { if (create.isShown && create.isEnabled && !activity.busy) action() }
    }

    fun openCreated(action: (() -> Unit)?) {
        open.visibility = if (action == null) View.GONE else View.VISIBLE
        open.isEnabled = !activity.busy
        open.setOnClickListener { if (open.isShown && !activity.busy) action?.invoke() }
    }

    fun message(id: Int) {
        notice.visibility = View.VISIBLE
        val value = activity.getString(id)
        if (notice.text != value) notice.text = value
    }
}

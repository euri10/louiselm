package dev.louiselm.capture

import android.annotation.SuppressLint
import android.graphics.Color
import android.text.TextUtils
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.ViewCompat

internal const val DELETE_RED = 0xC1121F

/** The card is one accessibility node. The optional trailing control also has a named action. */
@SuppressLint("ViewConstructor") // Built in code with bound controls and actions.
internal class PhoneSavedRow(
    activity: PhoneControlActivity,
    val source: PhoneOfflineSource,
    title: String,
    preview: String,
    metadata: String,
    identity: String,
    reason: String?,
    selecting: Boolean,
    selected: Boolean,
    accessory: Button?,
    open: () -> Unit,
    select: () -> Unit,
    delete: () -> Unit,
) : LinearLayout(activity) {
    private val titleView = TextView(activity)

    init {
        gravity = Gravity.CENTER_VERTICAL
        isBaselineAligned = false
        background = shape(if (selected) 0xDCE6F5 else PALE, 20)
        pad(18, 15, if (accessory != null) 10 else 18, 15)
        isSelected = selected
        isFocusable = true
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_YES
        contentDescription = listOfNotNull(title, preview, metadata, reason, identity).filter { it.isNotBlank() }.joinToString("\n")
        if (selecting && reason == null) addView(TextView(context).apply {
            background = if (selected) shape(INK, 9) else shape(PALE, 9, 0x78838D)
            if (selected) setCompoundDrawablesWithIntrinsicBounds(R.drawable.ic_saved_check, 0, 0, 0)
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }, LayoutParams(dp(26), dp(26)).apply { marginEnd = dp(14) })
        addView(LinearLayout(context).apply {
            orientation = VERTICAL
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            addView(titleView.apply {
                text = title
                label(18, true)
                maxLines = 2
                ellipsize = TextUtils.TruncateAt.END
            })
            if (preview.isNotEmpty()) addView(TextView(context).apply {
                text = preview
                label(17)
                maxLines = 2
                minLines = 2
                ellipsize = TextUtils.TruncateAt.END
                pad(0, 4, 0, 6)
            })
            for (line in listOfNotNull(metadata, reason).filter { it.isNotBlank() }) addView(TextView(context).apply {
                text = line
                label(15, ink = MUTED)
                pad(0, 4, 0, 0)
            })
        }, LayoutParams(0, -2, 1f))
        if (accessory != null && !selecting) {
            accessory.importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
            addView(accessory, dp(48), dp(48))
            ViewCompat.addAccessibilityAction(this, accessory.contentDescription) { _, _ -> accessory.performClick() }
        } else if (reason != null) {
            addView(android.widget.ImageView(context).apply {
                setImageResource(R.drawable.ic_lock)
                importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
            }, dp(28), dp(28))
        }
        setOnClickListener { if (!selecting) open() else if (reason == null) select() }
        if (reason == null) {
            setOnLongClickListener { select(); true }
            ViewCompat.addAccessibilityAction(this, context.getString(R.string.saved_select)) { _, _ -> select(); true }
            if (!selecting) ViewCompat.addAccessibilityAction(this, context.getString(R.string.saved_delete)) { _, _ -> delete(); true }
        }
    }

    /** Keep the reviewed item visible until its store commits. This row is replaced on reload. */
    fun removing() {
        val message = context.getString(R.string.saved_removing)
        accessibilityLiveRegion = ACCESSIBILITY_LIVE_REGION_POLITE
        contentDescription = "$message\n$contentDescription"
        isEnabled = false
        titleView.text = message
    }

    fun swipe(delete: () -> Unit): PhoneSwipeRow {
        val action = Button(context).apply {
            background = shape(DELETE_RED, 20)
            label(16, ink = Color.WHITE)
            setText(R.string.saved_delete)
            isAllCaps = false
            pad(0, 0, 20, 0)
            buttonGlyph(R.drawable.ic_saved_delete, ink = Color.WHITE)
            setOnClickListener { if (isShown) delete() }
        }
        return PhoneSwipeRow(this, action)
    }
}

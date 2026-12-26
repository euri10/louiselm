package dev.louiselm.capture

import android.annotation.SuppressLint
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.PersistableBundle
import android.text.SpannableString
import android.text.style.ForegroundColorSpan
import android.text.style.StyleSpan
import android.view.Gravity
import android.view.View
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import kotlin.math.roundToInt

/** Copy only an intact, currently authorized field. */
internal fun Context.copySessionField(value: String) {
    val clip = ClipData.newPlainText(null, value)
    clip.description.extras = PersistableBundle().apply {
        putBoolean("android.content.extra.IS_SENSITIVE", true)
    }
    getSystemService(ClipboardManager::class.java).setPrimaryClip(clip)
    if (Build.VERSION.SDK_INT < 33) Toast.makeText(this, R.string.phone_card_copied, Toast.LENGTH_SHORT).show()
}

internal enum class CardColour(val surface: Int, val badge: Int, val ink: Int) {
    RED(0xffffdddd.toInt(), 0xffd62c3f.toInt(), 0xffa90e22.toInt()),
    YELLOW(0xfffff0b8.toInt(), 0xffffce19.toInt(), 0xff704e00.toInt()),
    BLUE(0xffddebff.toInt(), 0xff246ada.toInt(), 0xff104cb8.toInt()),
    GREEN(0xffdaf5e6.toInt(), 0xff118057.toInt(), 0xff006844.toInt()),
}

internal fun SessionPriority.appearance(failure: String?) = when (this) {
    SessionPriority.ERROR -> Triple(CardColour.RED, R.drawable.ic_session_error,
        R.string.phone_state_error)
    SessionPriority.PERMISSION -> Triple(CardColour.YELLOW, R.drawable.ic_session_key, null)
    SessionPriority.UNREAD -> Triple(CardColour.YELLOW, R.drawable.ic_session_unread, R.string.phone_card_unread)
    SessionPriority.WARNING -> Triple(CardColour.YELLOW, R.drawable.ic_session_warning,
        if (failure == "warning") R.string.phone_session_warning else null)
    SessionPriority.WORKING -> Triple(CardColour.BLUE, R.drawable.ic_session_working, null)
    SessionPriority.IDLE -> Triple(CardColour.GREEN, R.drawable.ic_session_idle, null)
}

private fun shortId(id: String, agent: String, context: Context): String {
    val start = agent.length + 1
    if (id.codePointCount(start, id.length) <= 14) return id
    return context.getString(R.string.phone_card_short_id,
        id.substring(0, id.offsetByCodePoints(start, 7)), id.substring(id.offsetByCodePoints(id.length, -6)))
}

/** Beside session-5 only the end of the ID fits. It also differs most between Sessions. */
private fun PhoneControlSessionSummary.shownId(context: Context): String {
    val local = localId ?: return sessionId?.let { shortId(it, agent, context) }
        ?: context.getString(R.string.phone_card_no_id, agent)
    val id = sessionId ?: return context.getString(R.string.phone_card_local_id, local,
        context.getString(R.string.phone_card_no_id, agent))
    val start = agent.length + 1
    val tail = if (id.codePointCount(start, id.length) <= 6) id
        else context.getString(R.string.phone_card_short_id, id.substring(0, start),
            id.substring(id.offsetByCodePoints(id.length, -6)))
    return context.getString(R.string.phone_card_local_id, local, tail)
}

/** One live target for the lifetime of this view, including moves during a gesture. */
@SuppressLint("ViewConstructor") // Created only in code. A card requires an immutable target and a live read guard.
internal class PhoneSessionCard(
    context: Context,
    val target: PhoneControlTarget,
    private val current: () -> Boolean,
    open: (PhoneControlSessionSummary) -> Unit,
) : LinearLayout(context) {
    private val symbol = ImageView(context)
    private val heading = label(15f)
    private val name = label(20f).apply { typeface = Typeface.DEFAULT_BOLD }
    private val identifier = label(15f).apply { typeface = Typeface.MONOSPACE }
    private val warning = label(14f).apply { setText(R.string.phone_truncated) }
    private val copyName = ImageButton(context)
    private val copyId = ImageButton(context)
    var closing = false
        private set
    private var bound: PhoneControlSessionSummary? = null

    private fun dp(value: Int) = (value * resources.displayMetrics.density).roundToInt()

    private fun label(size: Float) = TextView(context).apply {
        textSize = size
        setTextColor(0xff17212b.toInt())
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }

    init {
        isFocusable = true
        gravity = Gravity.CENTER_VERTICAL
        setPadding(dp(16), dp(8), dp(6), dp(2))
        layoutParams = LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(10) }
        foreground = context.obtainStyledAttributes(intArrayOf(android.R.attr.selectableItemBackground)).let {
            try { it.getDrawable(0) } finally { it.recycle() }
        }
        symbol.setPadding(dp(10), dp(10), dp(10), dp(10))
        addView(symbol, LayoutParams(dp(42), dp(42)).apply { marginEnd = dp(14) })
        val column = LinearLayout(context)
        column.orientation = VERTICAL
        column.addView(heading)
        column.addView(field(name, copyName))
        column.addView(View(context).apply { setBackgroundColor(0x2217212b) }, LayoutParams(LayoutParams.MATCH_PARENT, dp(1)))
        column.addView(field(identifier, copyId))
        column.addView(warning)
        addView(column, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f))
        setOnClickListener { if (isShown && current()) bound?.let(open) }
    }

    private fun field(value: TextView, button: ImageButton): LinearLayout {
        val line = LinearLayout(context)
        line.gravity = Gravity.CENTER_VERTICAL
        line.addView(value, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f))
        button.setImageResource(R.drawable.ic_session_copy)
        button.setBackgroundResource(android.R.drawable.list_selector_background)
        line.addView(button, LayoutParams(dp(48), dp(48)))
        return line
    }

    private fun bindCopy(button: ImageButton, label: Int, description: String, value: String?) {
        button.contentDescription = context.getString(label, description)
        button.isEnabled = value != null
        button.alpha = if (value == null) 0.4f else 1f
        button.setOnClickListener {
            if (value == null || !isShown || !current()) return@setOnClickListener
            context.copySessionField(value)
        }
    }

    fun accessibilityFocus(): View? = when {
        isAccessibilityFocused -> this
        copyName.isAccessibilityFocused -> copyName
        copyId.isAccessibilityFocused -> copyId
        else -> null
    }

    fun bind(row: PhoneSessionRow, state: String, position: Int, count: Int, closing: Boolean = false) {
        check(row.target == target)
        this.closing = closing
        val summary = row.summary
        val title = summary.name.ifEmpty { context.getString(R.string.phone_voice_unnamed_session) }
        val displayId = summary.shownId(context)
        val (colour, icon, status) = row.priority.appearance(summary.failure)
        val text = if (closing) context.getString(R.string.phone_state_disposing)
            else if (summary.failure == "usage_limit") usageLimitText(context, summary.failureResetsAt)
            else status?.let { context.getString(it) } ?: state
        val description = context.getString(R.string.phone_card_description, text, title, summary.project, displayId)
        val identified = context.getString(R.string.phone_card_position, description, position, count)
        val spoken = if (summary.truncated) context.getString(R.string.phone_session_project, identified, warning.text) else identified
        if (bound == summary && contentDescription == spoken) return
        contentDescription = spoken
        bindCopy(copyName, R.string.phone_card_copy_name, identified, summary.name.takeIf { it.isNotEmpty() && !summary.nameTruncated })
        bindCopy(copyId, R.string.phone_card_copy_id, identified, summary.sessionId)
        val project = summary.project.substringAfterLast('/').ifEmpty { summary.project }
        heading.text = SpannableString(context.getString(R.string.phone_session_project, text, project)).apply {
            setSpan(StyleSpan(Typeface.BOLD), 0, text.length, 0)
            setSpan(ForegroundColorSpan(colour.ink), 0, text.length, 0)
        }
        if (bound == summary) return
        bound = summary
        background = GradientDrawable().apply {
            cornerRadius = dp(22).toFloat()
            setColor(colour.surface)
        }
        if (colour == CardColour.RED) symbol.setBackgroundResource(R.drawable.phone_octagon)
        else symbol.background = GradientDrawable().apply {
            cornerRadius = dp(21).toFloat()
            setColor(colour.badge)
        }
        symbol.setImageResource(icon)
        symbol.setColorFilter(if (colour == CardColour.YELLOW) 0xff392800.toInt() else Color.WHITE)
        name.text = title
        identifier.text = displayId
        warning.visibility = if (summary.truncated) VISIBLE else GONE
    }
}

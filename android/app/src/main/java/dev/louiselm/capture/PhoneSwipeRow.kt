package dev.louiselm.capture

import android.annotation.SuppressLint
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.widget.FrameLayout
import kotlin.math.abs

/**
 * A right drag reveals the action or explains why the card is locked.
 * A drag never activates it. Leave system edges and vertical drags to the parent.
 */
@SuppressLint("ViewConstructor") // Built in code with bound controls and actions.
internal class PhoneSwipeRow(
    private val card: View,
    private val action: View?,
    private val explainLock: (() -> Unit)? = null,
) : FrameLayout(card.context) {
    private val slop = ViewConfiguration.get(context).scaledTouchSlop
    private val reveal = dp(if (resources.configuration.fontScale > 1.4f) 136 else 112)
    private var startX = 0f
    private var startY = 0f
    private var initial = 0f
    private var tracking = false
    private var dragging = false

    init {
        if (action != null) {
            action.visibility = INVISIBLE
            action.importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
            addView(action, reveal + dp(20), -1)
        }
        addView(card, -1, -2)
    }

    override fun onInterceptTouchEvent(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                startX = event.x
                startY = event.y
                initial = card.translationX
                val edges = rootWindowInsets?.getInsets(WindowInsets.Type.systemGestures())
                tracking = event.rawX > maxOf(dp(24), edges?.left ?: 0) &&
                    event.rawX < rootView.width - maxOf(dp(24), edges?.right ?: 0) && startX >= initial
                dragging = false
            }
            MotionEvent.ACTION_MOVE -> {
                // A drag starting on a revealed action or system edge must cancel
                // the child click even when the pointer never leaves its bounds.
                if (!tracking) return abs(event.x - startX) > slop || abs(event.y - startY) > slop
                val dx = event.x - startX
                val dy = abs(event.y - startY)
                if (event.pointerCount != 1 || dy > slop && 2 * dy >= abs(dx)) {
                    tracking = false
                    return true
                }
                if (abs(dx) > slop && abs(dx) > 2 * dy && (dx > 0 || initial > 0)) {
                    dragging = true
                    parent.requestDisallowInterceptTouchEvent(true)
                    slide(dx)
                    return true
                }
            }
        }
        return false
    }

    private fun slide(dx: Float) {
        if (action == null) return
        card.translationX = (initial + dx).coerceIn(0f, reveal.toFloat())
        action.visibility = if (card.translationX > 0) VISIBLE else INVISIBLE
    }

    // This wrapper handles only intercepted drags. The two child controls own clicks.
    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (!dragging) return super.onTouchEvent(event)
        when (event.actionMasked) {
            MotionEvent.ACTION_MOVE -> slide(event.x - startX)
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                if (event.actionMasked == MotionEvent.ACTION_UP && event.x - startX >= reveal / 2) explainLock?.invoke()
                val open = event.actionMasked == MotionEvent.ACTION_UP && card.translationX >= reveal / 2
                slide(if (open) reveal.toFloat() else -reveal.toFloat())
                dragging = false
            }
        }
        return true
    }
}

package dev.louiselm.capture

import android.view.View
import android.view.ViewGroup
import android.widget.Button

/** Navigate through the same tabs as a tap or TalkBack click. */
internal fun PhoneControlActivity.savedRows(tab: String): List<PhoneSavedRow> {
    fun children(view: View): Sequence<View> = sequence {
        yield(view)
        if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(children(view.getChildAt(index)))
    }
    val tabs = children(conversation).filterIsInstance<Button>()
    tabs.single { it.isShown && it.text.toString().substringBefore(" ").substringBefore("\n") == tab }.performClick()
    return children(conversation).filterIsInstance<PhoneSavedRow>().toList()
}

internal fun swipeSavedRow(row: PhoneSavedRow, start: Float, dx: Float, dy: Float) {
    val wrapper = row.parent as? PhoneSwipeRow ?: row
    fun event(action: Int, x: Float, y: Float) {
        val motion = android.view.MotionEvent.obtain(0, 0, action, x, y, 0)
        wrapper.dispatchTouchEvent(motion)
        motion.recycle()
    }
    event(android.view.MotionEvent.ACTION_DOWN, start, 30f)
    event(android.view.MotionEvent.ACTION_MOVE, start + dx, 30f + dy)
    event(android.view.MotionEvent.ACTION_UP, start + dx, 30f + dy)
}

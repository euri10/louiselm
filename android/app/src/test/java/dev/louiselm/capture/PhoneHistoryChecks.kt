package dev.louiselm.capture

import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue

private fun tree(view: View): Sequence<View> = sequence {
    yield(view)
    if (view is ViewGroup) for (index in 0 until view.childCount) yieldAll(tree(view.getChildAt(index)))
}

/** History shows the status first. The exact operation appears only after Details is opened on its own card. */
internal fun assertHistoryOperationBehindDetails(root: View, operationId: String, status: String) {
    val row = tree(root).filterIsInstance<TextView>().single { it.text.toString().contains(operationId) }
    assertFalse("operation must stay hidden before Details", row.isShown)
    val card = (row.parent as View).parent as ViewGroup
    assertTrue("status must show before Details", tree(card).filterIsInstance<TextView>().any {
        it.isShown && it.text.toString() == status
    })
    val label = root.context.getString(R.string.phone_details)
    val toggle = tree(card).filterIsInstance<Button>().single { it.isShown && it.text.toString() == label }
    assertTrue(toggle.performClick())
    assertTrue("Details must show the operation", row.isShown)
    assertEquals("Details must name exactly this operation and status", 1, row.text.lines().count { it.endsWith(operationId) })
    assertTrue(row.text.contains(status))
}

package dev.louiselm.capture

import android.content.Intent
import dev.louiselm.capture.PhoneControlActivity.Companion.ATTENTION
import dev.louiselm.capture.PhoneControlActivity.Companion.CONTROLLER_ID
import dev.louiselm.capture.PhoneControlActivity.Companion.SUBJECT_ID

/** Legacy private Session links have no inbox actions. */
internal class PhoneAttentionNavigation(private val activity: PhoneControlActivity) {
    var attentionNavigation = false
        private set

    fun readIntent(intent: Intent) {
        attentionNavigation = intent.getBooleanExtra(ATTENTION, false) || intent.hasExtra(CONTROLLER_ID) ||
            intent.hasExtra(SUBJECT_ID)
        activity.sessionScreen.target = try {
            val controller = intent.getStringExtra(CONTROLLER_ID)
            val subject = intent.getStringExtra(SUBJECT_ID)
            if (controller != null && subject != null) PhoneControlTarget(controller, subject) else null
        } catch (_: IllegalArgumentException) {
            null
        }
    }

    fun invalidTarget() = attentionNavigation && activity.sessionScreen.target == null
}

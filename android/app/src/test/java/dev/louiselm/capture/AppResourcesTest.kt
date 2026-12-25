package dev.louiselm.capture

import android.graphics.drawable.AdaptiveIconDrawable
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30, 34], qualifiers = "en")
class AppResourcesTest {
    @Test
    fun launcherUsesAnAdaptiveMask() {
        val application = RuntimeEnvironment.getApplication()
        assertTrue(application.applicationInfo.loadIcon(application.packageManager) is AdaptiveIconDrawable)
    }

    @Test
    fun countMessagesUseSingularAndPluralGrammar() {
        val application = RuntimeEnvironment.getApplication()
        val resources = application.resources
        for (id in listOf(R.plurals.setup_destination, R.plurals.setup_upload, R.plurals.setup_transfer,
            R.plurals.setup_waiting, R.plurals.upload_failures)) {
            val name = resources.getResourceEntryName(id)
            for (count in listOf(0, 1, 2)) {
                val text = resources.getQuantityString(id, count, count)
                val phrase = if (id == R.plurals.upload_failures) {
                    if (count == 1) "1 upload needs" else "$count uploads need"
                } else {
                    if (count == 1) "1 note" else "$count notes"
                }
                assertTrue("$name ($count): $text", Regex("""\b${Regex.escape(phrase)}\b""").containsMatchIn(text))
            }
        }
    }
}

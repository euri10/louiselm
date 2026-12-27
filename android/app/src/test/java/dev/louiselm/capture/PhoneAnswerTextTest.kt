package dev.louiselm.capture

import android.graphics.Typeface
import android.text.Spanned
import android.text.style.ClickableSpan
import android.text.style.ImageSpan
import android.text.style.LeadingMarginSpan
import android.text.style.RelativeSizeSpan
import android.text.style.StyleSpan
import android.text.style.TypefaceSpan
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30])
class PhoneAnswerTextTest {
    private fun render(raw: String) = formatAnswer(raw, 18)

    private inline fun <reified T> Spanned.ranges() = getSpans(0, length, T::class.java).associateBy {
        subSequence(getSpanStart(it), getSpanEnd(it)).toString()
    }

    @Test
    fun stylesOnlyTheMatchedWordsAndKeepsListOrderAndIndentation() {
        val text = render("# 🗺 Maps\n* **North** *trail*\n  + _Lake_\n12. __Open__ `a_b`\n   3) Read") as Spanned
        assertEquals("🗺 Maps\n• North trail\n  • Lake\n12. Open a_b\n   3) Read", text.toString())
        assertEquals(mapOf("🗺 Maps" to Typeface.BOLD, "North" to Typeface.BOLD, "trail" to Typeface.ITALIC,
            "Lake" to Typeface.ITALIC, "Open" to Typeface.BOLD), text.ranges<StyleSpan>().mapValues { it.value.style })
        assertTrue(text.ranges<RelativeSizeSpan>().getValue("🗺 Maps").sizeChange > 1f)
        assertEquals("monospace", text.ranges<TypefaceSpan>().getValue("a_b").family)
        assertEquals(4, text.ranges<LeadingMarginSpan>().size)
    }

    @Test
    fun codeAndLinksAreInertAndKeepAllWords() {
        val raw = "**Use _both_** [map](https://example.org/a_b)\n```sh\n  *a* **b**\n# heading\n```\n`**c**`"
        val text = render(raw) as Spanned
        assertEquals("Use both map (https://example.org/a_b)\nsh\n  *a* **b**\n# heading\n**c**", text.toString())
        assertEquals(setOf("Use both", "both"), text.ranges<StyleSpan>().keys)
        assertTrue(text.ranges<TypefaceSpan>().keys.any { "  *a* **b**\n# heading" in it })
        assertTrue(text.ranges<ClickableSpan>().isEmpty())
        assertTrue(text.ranges<ImageSpan>().isEmpty())
    }

    @Test
    fun tableRowsRepeatTheirHeadersAndKeepInlineFormattingInReadingOrder() {
        val raw = "| **Name** | Value |\n|---|---|\n| *A* | B |"
        val pair = render(raw)
        assertEquals("Name: A\nValue: B", pair.toString())
        assertEquals(Typeface.ITALIC, (pair as Spanned).ranges<StyleSpan>().getValue("A").style)
        val table = "Day | Trail | Note\n:--- | :---: | ---:\nMon | `Bay` | [map](https://example.org)\n| Tue | Hill | |"
        val text = render("## Plan\n$table\nDone") as Spanned
        assertEquals("Plan\nDay: Mon\nTrail: Bay\nNote: map (https://example.org)\n\nDay: Tue\nTrail: Hill\nNote: \nDone",
            text.toString())
        for (label in listOf("Day", "Trail", "Note")) {
            assertEquals(Typeface.BOLD, text.ranges<StyleSpan>().getValue(label).style)
        }
        assertEquals("monospace", text.ranges<TypefaceSpan>().getValue("Bay").family)
        assertTrue(text.ranges<ClickableSpan>().isEmpty())
    }

    @Test
    fun incompleteAmbiguousAndExcessiveTablesStayLiteral() {
        val header = "| Place | Time |\n| --- | --- |"
        val row = "\n| Lake | Noon |"
        for (raw in listOf(
            header, header + "\n| Lake |", header + row + "\n| Extra | Pipe | Here |",
            header + "\n| **unfinished | Noon |", header + "\n| a\\|b | Noon |",
            "| A | B |\n| --- |\n| Lake | Noon |", "| | B |\n| --- | --- |$row",
            header + row.repeat(65), header.replace("Place", "p".repeat(2000)) + row.repeat(6),
        )) assertEquals(raw, render(raw).toString())
        val table = header + row
        assertEquals(table, render("```\n$table\n```").toString())
    }

    @Test
    fun malformedOrUnsupportedSyntaxIsLiteral() {
        for (raw in listOf(
            "**cut *short", "a_b_c", "2 * 3 * 4", "##", "####### title", "\\*escaped\\*",
            "![alt **text**](https://example.org)", "[oops](unfinished", "<b>**tag**</b>",
            "| **Name** | Value |\n|---|oops|\n| *A* | B |", "`unfinished **code**", "~~~\n**cut**",
            "```kt\n# plain\n```oops\n", "```\n```", "    **indented code**", "x".repeat(8192),
        )) assertEquals(raw, render(raw).toString())
    }

    @Test
    fun emphasisCanEndTogetherAndEmptyCodeCannotEraseTheWholeAnswer() {
        val text = render("**Read *both***") as Spanned
        assertEquals("Read both", text.toString())
        assertEquals(Typeface.BOLD, text.ranges<StyleSpan>().getValue("Read both").style)
        assertEquals(Typeface.ITALIC, text.ranges<StyleSpan>().getValue("both").style)
        assertEquals("` `", render("` `").toString())
    }
}

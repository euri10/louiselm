package dev.louiselm.capture

import android.graphics.Color
import android.graphics.Typeface
import android.text.SpannableString
import android.text.Spanned
import android.text.style.BackgroundColorSpan
import android.text.style.LeadingMarginSpan
import android.text.style.RelativeSizeSpan
import android.text.style.StyleSpan
import android.text.style.TypefaceSpan

// Limit both parser work and Android's cost of copying/layout of densely styled text.
private const val MAX_SPANS = 128
private const val MAX_DEPTH = 8
private const val MAX_TABLE_CHARS = 8192

private val dividerCell = Regex(":?-{3,}:?")

private val heading = Regex("^#{1,6} (?=\\S)")
private val listItem = Regex("^( {0,12})([-+*]|[0-9]{1,9}[.)]) (?=\\S)")
private val fence = Regex("^ {0,3}(`{3,}|~{3,})([^`~]*)$")

/** Format a single bounded assistant message for display at [em] pixels. Never interpret HTML or create actions. */
internal fun formatAnswer(raw: String, em: Int): CharSequence = AnswerText(em).render(raw)

private class AnswerText(private val em: Int) {
    private data class Span(val value: Any, val start: Int, val end: Int)
    private data class Open(val marker: String, val start: Int)

    private val text = StringBuilder()
    private val spans = mutableListOf<Span>()

    private fun style(value: Any, start: Int) {
        spans.add(Span(value, start, text.length))
    }

    private fun code(start: Int) {
        style(TypefaceSpan("monospace"), start)
        style(BackgroundColorSpan(Color.BLACK or PALE), start)
    }

    fun render(raw: String): CharSequence {
        val lines = raw.split('\n')
        var i = 0
        while (i < lines.size) {
            if (i > 0) text.append('\n')
            val line = lines[i++]
            if (line.isEmpty()) continue
            val opening = fence.matchEntire(line)
            if (opening == null) {
                val start = text.length
                val count = spans.size
                val first = i - 1
                val headers = tableHeaders(line, lines.getOrNull(i))
                val formatted = if (headers == null) paragraph(line) else {
                    i++ // Skip the divider.
                    val body = i
                    while (i < lines.size && '|' in lines[i] && !fence.matches(lines[i])) i++
                    table(headers, lines.subList(body, i))
                }
                if (!formatted) {
                    // Roll back the entire paragraph or table, including any earlier cells.
                    text.setLength(start)
                    spans.subList(count, spans.size).clear()
                    lines.subList(first, i).joinTo(text, "\n")
                }
            } else {
                val marker = opening.groupValues[1]
                val first = i
                while (i < lines.size && lines[i].trim() != marker) i++
                if (i == lines.size || (first until i).all { lines[it].isBlank() }) {
                    // Never reparse the contents of an unfinished block as prose.
                    text.append(line)
                    for (j in first..minOf(i, lines.lastIndex)) text.append('\n').append(lines[j])
                } else {
                    val start = text.length
                    val info = opening.groupValues[2].trim()
                    if (info.isNotEmpty()) text.append(info).append('\n')
                    for (j in first until i) {
                        if (j > first) text.append('\n')
                        text.append(lines[j])
                    }
                    code(start)
                }
                i++
            }
            if (spans.size > MAX_SPANS) return raw
        }
        if (text.isBlank()) return raw
        if (spans.isEmpty()) return text.toString()
        val result = SpannableString(text.toString())
        for (span in spans) result.setSpan(span.value, span.start, span.end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
        return result
    }

    private fun cells(line: String) = line.trim().removePrefix("|").removeSuffix("|").split('|').map { it.trim() }

    private fun tableHeaders(line: String, divider: String?): List<String>? {
        if (divider == null || '|' !in line || '|' !in divider || line.startsWith("    ") || line.startsWith('\t')) return null
        val markers = cells(divider)
        if (markers.size < 2 || !markers.all(dividerCell::matches)) return null
        return cells(line).takeIf { it.size == markers.size && it.none(String::isEmpty) }
    }

    // Keep each value with its heading when the answer wraps, including in the spoken label.
    private fun table(headers: List<String>, rows: List<String>): Boolean {
        val start = text.length
        for ((index, row) in rows.withIndex()) {
            val values = cells(row)
            if (values.size != headers.size) return false
            if (index > 0) text.append("\n\n")
            for (column in headers.indices) {
                if (column > 0) text.append('\n')
                val label = text.length
                if (!inline(headers[column], 0)) return false
                style(StyleSpan(Typeface.BOLD), label)
                text.append(": ")
                if (!inline(values[column], 0)) return false
                // Repeated headings can expand a short source far beyond one message.
                if (text.length - start > MAX_TABLE_CHARS || spans.size > MAX_SPANS) return false
            }
        }
        return rows.isNotEmpty()
    }

    private fun paragraph(line: String): Boolean {
        val start = text.length
        val title = heading.find(line)
        val item = listItem.find(line)
        if (title != null) {
            if (!inline(line, title.value.length)) return false
            style(StyleSpan(Typeface.BOLD), start)
            style(RelativeSizeSpan(when (title.value.length) {
                2 -> 1.35f
                3 -> 1.2f
                else -> 1.1f
            }), start)
        } else if (item != null) {
            val indent = item.groupValues[1]
            val marker = item.groupValues[2]
            text.append(indent).append(if (marker.length == 1) "•" else marker).append(' ')
            if (!inline(line, item.value.length)) return false
            style(LeadingMarginSpan.Standard(0, em * item.value.length.coerceAtMost(8) / 2), start)
        } else {
            if (line.startsWith("    ") || line.startsWith('\t')) return false
            return inline(line, 0)
        }
        return true
    }

    // One forward pass. Searches consume the match or stop the line. No backtracking over open signs.
    private fun inline(line: String, offset: Int): Boolean {
        val open = mutableListOf<Open>()
        var i = offset
        while (i < line.length) {
            if (spans.size > MAX_SPANS) return false
            val c = line[i]
            when (c) {
                '<', '|', '\\' -> return false
                '`' -> {
                    val end = line.indexOf('`', i + 1)
                    if (end <= i + 1) return false
                    val start = text.length
                    text.append(line, i + 1, end)
                    code(start)
                    i = end + 1
                }
                '[' -> {
                    if (line.getOrNull(i - 1) == '!') return false
                    val label = line.indexOf(']', i + 1)
                    if (label <= i + 1 || line.getOrNull(label + 1) != '(') return false
                    val end = line.indexOf(')', label + 2)
                    if (end <= label + 2) return false
                    val name = line.substring(i + 1, label)
                    val target = line.substring(label + 2, end)
                    if ('[' in name || '(' in target || target.any { it.isWhitespace() }) return false
                    text.append(name).append(" (").append(target).append(')')
                    i = end + 1
                }
                '*', '_' -> {
                    val first = i
                    while (i < line.length && line[i] == c) i++
                    if (i - first > 3) return false
                    val marker = line.substring(first, i)
                    val before = line.getOrNull(first - 1)
                    val after = line.getOrNull(i)
                    if (before?.isLetterOrDigit() == true && after?.isLetterOrDigit() == true) {
                        text.append(marker)
                    } else if (before?.isWhitespace() == false && open.lastOrNull()?.marker?.first() == c) {
                        if (!closeEmphasis(open, marker)) return false
                    } else if (after?.isWhitespace() == false) {
                        if (open.size == MAX_DEPTH) return false
                        open.add(Open(marker, text.length))
                    } else text.append(marker)
                }
                else -> text.append(line[i++])
            }
        }
        return open.isEmpty()
    }

    // A single run can close both styles, as in **read *both***.
    private fun closeEmphasis(open: MutableList<Open>, marker: String): Boolean {
        var remaining = marker.length
        while (remaining > 0) {
            val (sign, start) = open.removeLastOrNull() ?: return false
            if (sign.first() != marker.first() || sign.length > remaining || start == text.length) return false
            val face = when (sign.length) {
                1 -> Typeface.ITALIC
                2 -> Typeface.BOLD
                else -> Typeface.BOLD_ITALIC
            }
            style(StyleSpan(face), start)
            remaining -= sign.length
        }
        return true
    }
}

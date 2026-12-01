package dev.rcsessions.app.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

private sealed interface Block {
    data class Para(val text: String) : Block
    data class Heading(val level: Int, val text: String) : Block
    data class Code(val text: String) : Block
    data class ListItem(val marker: String, val text: String, val indent: Int) : Block
    data class Quote(val text: String) : Block
    data class Table(val rows: List<List<String>>) : Block
    data object Rule : Block
}

private fun parse(md: String): List<Block> {
    val out = mutableListOf<Block>()
    val lines = md.lines()
    var i = 0
    val para = StringBuilder()
    fun flush() { if (para.isNotBlank()) out += Block.Para(para.toString().trim()); para.clear() }
    while (i < lines.size) {
        val line = lines[i]
        val t = line.trim()
        when {
            t.startsWith("```") -> {
                flush(); i++
                val sb = StringBuilder()
                while (i < lines.size && !lines[i].trim().startsWith("```")) { sb.appendLine(lines[i]); i++ }
                out += Block.Code(sb.toString().trimEnd())
            }
            t.isEmpty() -> flush()
            Regex("^#{1,6} ").containsMatchIn(t) -> { flush(); val l = t.takeWhile { it == '#' }.length; out += Block.Heading(l, t.drop(l).trim()) }
            Regex("^(-{3,}|\\*{3,}|_{3,})$").matches(t) -> { flush(); out += Block.Rule }
            t.startsWith(">") -> { flush(); out += Block.Quote(t.removePrefix(">").trim()) }
            t.startsWith("|") -> {
                flush()
                val rows = mutableListOf<List<String>>()
                while (i < lines.size && lines[i].trim().startsWith("|")) {
                    val cells = lines[i].trim().trim('|').split("|").map { it.trim() }
                    if (!cells.all { Regex("^:?-{2,}:?$").matches(it) }) rows += cells
                    i++
                }
                out += Block.Table(rows); continue
            }
            Regex("^([-*+]|\\d+[.)]) ").containsMatchIn(t) -> {
                flush()
                val m = Regex("^([-*+]|\\d+[.)]) (.*)").find(t)!!
                val marker = m.groupValues[1].let { if (it in listOf("-", "*", "+")) "•" else it }
                out += Block.ListItem(marker, m.groupValues[2], (line.length - line.trimStart().length) / 2)
            }
            else -> { if (para.isNotEmpty()) para.append('\n'); para.append(t) }
        }
        i++
    }
    flush()
    return out
}

/** Inline Markdown: **bold**, *italic*, `code`, [links](url), ~~strike~~. */
fun inline(text: String, codeBg: Color, link: Color): AnnotatedString = buildAnnotatedString {
    val re = Regex("""\*\*(.+?)\*\*|__(.+?)__|`([^`]+)`|\[([^\]]+)\]\(([^)\s]+)\)|(?<![\w*])\*(?!\s)(.+?)\*(?!\w)|~~(.+?)~~|(https?://[^\s)]+)""")
    var pos = 0
    for (m in re.findAll(text)) {
        append(text.substring(pos, m.range.first))
        val g = m.groupValues
        when {
            g[1].isNotEmpty() || g[2].isNotEmpty() -> withStyle(SpanStyle(fontWeight = FontWeight.Bold)) { append(g[1].ifEmpty { g[2] }) }
            g[3].isNotEmpty() -> withStyle(SpanStyle(fontFamily = FontFamily.Monospace, background = codeBg, fontSize = 13.sp)) { append(g[3]) }
            g[4].isNotEmpty() -> withLink(LinkAnnotation.Url(g[5], TextLinkStyles(SpanStyle(color = link, textDecoration = TextDecoration.Underline)))) { append(g[4]) }
            g[6].isNotEmpty() -> withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { append(g[6]) }
            g[7].isNotEmpty() -> withStyle(SpanStyle(textDecoration = TextDecoration.LineThrough)) { append(g[7]) }
            g[8].isNotEmpty() -> withLink(LinkAnnotation.Url(g[8], TextLinkStyles(SpanStyle(color = link, textDecoration = TextDecoration.Underline)))) { append(g[8]) }
        }
        pos = m.range.last + 1
    }
    append(text.substring(pos))
}

@Composable
fun Markdown(md: String) {
    val blocks = remember(md) { parse(md) }
    val codeBg = MaterialTheme.colorScheme.surfaceVariant
    val link = MaterialTheme.colorScheme.primary
    SelectionContainer {
        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            blocks.forEach { b ->
                when (b) {
                    is Block.Para -> Text(inline(b.text, codeBg, link))
                    is Block.Heading -> Text(inline(b.text, codeBg, link), fontWeight = FontWeight.Bold,
                        fontSize = when (b.level) { 1 -> 22.sp; 2 -> 19.sp; 3 -> 17.sp; else -> 15.sp })
                    is Block.Code -> Text(b.text, Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).background(codeBg)
                        .horizontalScroll(rememberScrollState()).padding(10.dp), fontFamily = FontFamily.Monospace, fontSize = 12.sp, softWrap = false)
                    is Block.ListItem -> Row(Modifier.padding(start = (b.indent * 14).dp)) {
                        Text(b.marker, Modifier.width(22.dp)); Text(inline(b.text, codeBg, link))
                    }
                    is Block.Quote -> Text(inline(b.text, codeBg, link), Modifier.padding(start = 10.dp), fontStyle = FontStyle.Italic,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                    is Block.Table -> Column(Modifier.horizontalScroll(rememberScrollState())) {
                        b.rows.forEachIndexed { r, cells ->
                            Row {
                                cells.forEach { c ->
                                    Text(inline(c, codeBg, link), Modifier.width(140.dp).padding(4.dp), fontSize = 13.sp,
                                        fontWeight = if (r == 0) FontWeight.SemiBold else FontWeight.Normal)
                                }
                            }
                            if (r == 0) HorizontalDivider()
                        }
                    }
                    Block.Rule -> HorizontalDivider()
                }
            }
        }
    }
}

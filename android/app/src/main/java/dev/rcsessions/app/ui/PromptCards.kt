package dev.rcsessions.app.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.rcsessions.app.*

@Composable
private fun Card(content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxWidth().heightIn(max = 420.dp).padding(8.dp).clip(RoundedCornerShape(12.dp))
        .background(MaterialTheme.colorScheme.surfaceVariant).verticalScroll(rememberScrollState()).padding(12.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp), content = content)
}

/** Allow / Always allow / Deny for a tool permission prompt. */
@Composable
fun PermissionCard(p: PendingPrompt, decide: (String) -> Unit) {
    Card {
        Text("Claude wants to use ${p.tool ?: "a tool"}", fontWeight = FontWeight.SemiBold)
        p.summary?.let { Text(it, fontFamily = FontFamily.Monospace, fontSize = 12.sp, maxLines = 10) }
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton({ decide("deny") }) { Text("Deny", color = MaterialTheme.colorScheme.error) }
            if (p.canAlways == true) OutlinedButton({ decide("always") }) { Text("Always allow") }
            Button({ decide("allow") }) { Text("Allow") }
        }
    }
}

/** AskUserQuestion: one page per question, options plus "Other". */
@Composable
fun QuestionCard(p: PendingPrompt, submit: (List<QuestionAnswer>) -> Unit) {
    val qs = p.questions ?: return
    var page by remember(p.at) { mutableIntStateOf(0) }
    val answers = remember(p.at) { mutableStateListOf(*Array(qs.size) { QuestionAnswer() }) }
    fun answered(i: Int) = answers[i].selected.isNotEmpty() || answers[i].other.isNotBlank()
    Card {
        if (qs.size > 1) Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            qs.forEachIndexed { i, q -> FilterChip(page == i, { page = i }, { Text(q.header.ifEmpty { "Q${i + 1}" }) }) }
        }
        val q = qs[page]
        Text(q.question, fontWeight = FontWeight.SemiBold)
        q.options.forEachIndexed { j, o ->
            val on = j in answers[page].selected
            Row(Modifier.fillMaxWidth().clickable {
                val a = answers[page]
                answers[page] = if (q.multiSelect) a.copy(selected = if (on) a.selected - j else a.selected + j)
                else QuestionAnswer(listOf(j), "")
                if (!q.multiSelect && page < qs.size - 1) page++
            }, verticalAlignment = Alignment.CenterVertically) {
                if (q.multiSelect) Checkbox(on, null) else RadioButton(on, null)
                Column(Modifier.padding(start = 6.dp)) {
                    Text(o.label)
                    o.description?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
                }
            }
            if (on && !o.preview.isNullOrBlank()) Text(o.preview, fontFamily = FontFamily.Monospace, fontSize = 11.sp)
        }
        OutlinedTextField(answers[page].other, { v ->
            val a = answers[page]
            answers[page] = a.copy(other = v, selected = if (!q.multiSelect && v.isNotEmpty()) emptyList() else a.selected)
        }, label = { Text("Other") }, modifier = Modifier.fillMaxWidth())
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (qs.size > 1 && page < qs.size - 1) OutlinedButton({ page++ }, enabled = answered(page)) { Text("Next") }
            Button({ submit(answers.toList()) }, enabled = answers.indices.all { answered(it) }) { Text("Submit answers") }
        }
    }
}

/** A menu read off the terminal: tapping an option sends its number. */
@Composable
fun MenuCard(m: TerminalMenu, screen: String?, press: (String) -> Unit, typeText: (String) -> Unit) {
    var showScreen by remember { mutableStateOf(false) }
    var textFor by remember { mutableStateOf<MenuOption?>(null) }
    var text by remember { mutableStateOf("") }
    Card {
        m.tabs?.let { Text(it, style = MaterialTheme.typography.labelSmall) }
        m.title?.let { Text(it, fontWeight = FontWeight.SemiBold) }
        m.options.forEach { o ->
            Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp))
                .background(if (o.cursor) MaterialTheme.colorScheme.primary.copy(alpha = 0.15f) else androidx.compose.ui.graphics.Color.Transparent)
                .clickable { press(o.n.toString()); if (o.takesText) textFor = o }.padding(6.dp)) {
                Text(if (o.checked == true) "[x] " else if (o.checked == false) "[ ] " else "${o.n}. ", fontFamily = FontFamily.Monospace)
                Column {
                    Text(o.label)
                    o.description?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
                }
            }
        }
        textFor?.let {
            OutlinedTextField(text, { text = it }, label = { Text(it.label) }, modifier = Modifier.fillMaxWidth())
            Button({ typeText(text); text = ""; textFor = null }) { Text("Send") }
        }
        m.hint?.let { Text(it, style = MaterialTheme.typography.labelSmall) }
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedButton({ press("esc") }) { Text("Esc") }
            if (m.multi || m.tabs != null) OutlinedButton({ press("tab") }) { Text("Next ⇥") }
            OutlinedButton({ press("enter") }) { Text("↵") }
            if (screen != null) TextButton({ showScreen = !showScreen }) { Text("Terminal") }
        }
        if (showScreen && screen != null) TerminalText(screen)
    }
}

/** A settings dialog with ←/→ rows (toggles, ‹ › values) and action rows. */
@Composable
fun FormCard(f: TerminalForm, press: (Int, String) -> Unit, cancel: () -> Unit) {
    Card {
        Text(f.title, fontWeight = FontWeight.SemiBold)
        f.description?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
        f.rows.forEachIndexed { i, r ->
            when {
                r.isToggle -> SwitchRow(r.label, r.value == "true") { press(i, "right") }
                r.value != null -> Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(r.label, Modifier.weight(1f))
                    TextButton({ press(i, "left") }) { Text("‹") }
                    Text(r.value)
                    TextButton({ press(i, "right") }) { Text("›") }
                }
                else -> Button({ press(i, "enter") }) { Text(r.label) }
            }
        }
        f.hint?.let { Text(it, style = MaterialTheme.typography.labelSmall) }
        TextButton(cancel) { Text("Cancel") }
    }
}

/** Waiting on something no hook or parser described: show the terminal screen. */
@Composable
fun TerminalCard(waiting: String, screen: String) {
    Card {
        Text("Waiting: $waiting", fontWeight = FontWeight.SemiBold)
        TerminalText(screen)
        Text("Use the keys row (••• → Show keys) to answer.", style = MaterialTheme.typography.labelSmall)
    }
}

@Composable
fun TerminalText(screen: String) {
    Text(screen, Modifier.horizontalScroll(rememberScrollState()), fontFamily = FontFamily.Monospace, fontSize = 10.sp, softWrap = false)
}

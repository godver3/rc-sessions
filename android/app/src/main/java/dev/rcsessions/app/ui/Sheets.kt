package dev.rcsessions.app.ui

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import dev.rcsessions.app.*
import kotlinx.coroutines.launch
import java.time.Duration
import java.time.Instant

private val permissionModes = listOf("" to "Mac default", "default" to "Ask", "acceptEdits" to "Accept edits", "auto" to "Auto", "plan" to "Plan")

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun NewSessionSheet(store: SessionStore, initialFolder: String?, onDismiss: () -> Unit, onStarted: (StartResult, String) -> Unit) {
    var folder by remember { mutableStateOf(initialFolder ?: "") }
    var name by remember { mutableStateOf("") }
    var prompt by remember { mutableStateOf("") }
    var mode by remember { mutableStateOf("") }
    var model by remember { mutableStateOf(store.defaultModel.value) }
    var effort by remember { mutableStateOf(store.defaultEffort.value) }
    val attachments = remember { mutableStateListOf<Attachment>() }
    var starting by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var askTrust by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()

    fun start(trust: Boolean = false) = scope.launch {
        val c = store.client ?: return@launch
        starting = true; error = null
        try {
            val r = c.startSession(folder, name.trim(), prompt.trim(), mode.ifEmpty { null }, model.ifEmpty { null }, effort.ifEmpty { null },
                attachments.map { it.jpeg }, trust)
            onStarted(r, name.trim().ifEmpty { prompt.trim().take(60).ifEmpty { "New session" } })
        } catch (e: HelperError) {
            if (e.needsTrust) askTrust = true else error = e.message
        } catch (e: Exception) { error = e.message } finally { starting = false }
    }

    ModalBottomSheet(onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.padding(16.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text("New session", style = MaterialTheme.typography.titleLarge)
            OptionPicker("Folder", store.folders("").map { it.path to it.name.ifEmpty { it.path } }, folder) { folder = it }
            if (folder.isNotEmpty()) Text(folder, style = MaterialTheme.typography.bodySmall)
            OutlinedTextField(name, { name = it }, label = { Text("Name (optional)") }, singleLine = true, modifier = Modifier.fillMaxWidth())
            OutlinedTextField(prompt, { prompt = it }, label = { Text("First message (optional)") }, minLines = 3, maxLines = 8, modifier = Modifier.fillMaxWidth())
            Row { AttachButton { attachments.addAll(it) }; Text("Screenshots, sent with the first message", Modifier.padding(top = 12.dp), style = MaterialTheme.typography.bodySmall) }
            AttachmentStrip(attachments)
            ModelPicker(store, model) { model = it }
            EffortPicker(store, effort) { effort = it }
            OptionPicker("Permissions", permissionModes, mode) { mode = it }
            Text("Starts `claude --remote-control` in this folder on your Mac.", style = MaterialTheme.typography.bodySmall)
            error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                TextButton(onDismiss) { Text("Cancel") }
                Button({ start() }, enabled = folder.isNotEmpty() && !starting) { Text(if (starting) "Starting…" else "Start") }
            }
            Spacer(Modifier.height(24.dp))
        }
    }
    if (askTrust) AlertDialog({ askTrust = false }, title = { Text("Trust this folder?") },
        text = { Text("Claude Code hasn't run in $folder before. It asks you to confirm it's a project you created or trust, since Claude will be able to read, edit and run files there.") },
        confirmButton = { TextButton({ askTrust = false; start(trust = true) }) { Text("Trust and start") } },
        dismissButton = { TextButton({ askTrust = false }) { Text("Cancel") } })
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun UsageScreen(store: SessionStore, onBack: () -> Unit) {
    val scope = rememberCoroutineScope()
    LaunchedEffect(Unit) { store.loadUsage() }
    Scaffold(topBar = {
        TopAppBar(title = { Text("Usage") }, navigationIcon = { BackButton(onBack) }, actions = {
            if (store.usageLoading) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
            else IconButton({ scope.launch { store.loadUsage(force = true) } }) { Icon(Icons.Default.Refresh, "Refresh") }
        })
    }) { pad ->
        Column(Modifier.padding(pad).padding(16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            store.usageError?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            val u = store.usage
            if (u == null) Text(if (store.usageLoading) "Reading /usage on the Mac (about 10 s)…" else "No reading yet.")
            u?.limits?.forEach { l ->
                Column {
                    Row { Text(l.label, Modifier.weight(1f), fontWeight = FontWeight.SemiBold); Text("${l.percent.toInt()}%") }
                    LinearProgressIndicator({ (l.percent / 100).toFloat().coerceIn(0f, 1f) }, Modifier.fillMaxWidth().padding(vertical = 4.dp),
                        color = if (l.percent >= 90) Color(0xFFFF3B30) else MaterialTheme.colorScheme.primary)
                    pace(l)?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
                    l.resets?.let { Text("Resets $it", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant) }
                }
            }
            u?.fetchedAt?.let { parseTime(it) }?.let { Text("Read ${relativeTime(it)} ago", style = MaterialTheme.typography.labelSmall) }
        }
    }
}

/** How usage compares with time gone in the window (same maths as iOS UsageLimit.pace). */
private fun pace(l: UsageLimit): String? {
    val resets = parseTime(l.resetsAt) ?: return null
    val wh = l.windowHours?.takeIf { it > 0 } ?: return null
    val window = wh * 3600; val left = Duration.between(Instant.now(), resets).seconds.toDouble()
    if (left <= 0 || left > window) return null
    val elapsed = (1 - left / window) * 100
    val delta = l.percent - elapsed
    val ahead = if (delta > 0) "${delta.toInt()} points ahead of" else "${(-delta).toInt()} points behind"
    return "${elapsed.toInt()}% of the window gone; $ahead the clock"
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun NotesScreen(store: SessionStore, onBack: () -> Unit) {
    val ctx = LocalContext.current
    LaunchedEffect(Unit) { store.loadNotes(); store.markNotesSeen() }
    Scaffold(topBar = {
        TopAppBar(title = { Text("Notifications") }, navigationIcon = { BackButton(onBack) }, actions = {
            if (store.notes.isNotEmpty()) TextButton({ store.clearNotes() }) { Text("Clear all") }
        })
    }) { pad ->
        LazyColumn(Modifier.padding(pad).fillMaxSize(), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            if (store.notes.isEmpty()) item { Text("No notifications. Scripts and agents can send them with helper/notify.js or POST /api/notes.") }
            items(store.notes, key = { it.id }) { n ->
                val link = n.url ?: Regex("https?://\\S+").find(n.body)?.value
                Card(onClick = { link?.let { openUrl(ctx, it) } }, Modifier.fillMaxWidth()) {
                    Row(Modifier.padding(12.dp)) {
                        Column(Modifier.weight(1f)) {
                            if (n.title.isNotEmpty()) Text(n.title, fontWeight = FontWeight.SemiBold)
                            Text(n.body)
                            Text(listOfNotNull(n.source, relativeTime(parseTime(n.createdAt))).joinToString(" · "), style = MaterialTheme.typography.labelSmall)
                        }
                        IconButton({ store.deleteNote(n) }) { Icon(Icons.Default.Delete, "Delete") }
                    }
                }
            }
        }
    }
}

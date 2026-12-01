package dev.rcsessions.app.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.widget.Toast
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.rcsessions.app.*
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.time.Duration
import java.time.Instant

private const val PINNED = "\u0000pinned"
private const val RUNNING = "\u0000running"
private const val NEW = "\u0000new"

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ListScreen(store: SessionStore, open: (Screen) -> Unit) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    var search by remember { mutableStateOf("") }
    var menuOpen by remember { mutableStateOf(false) }
    var newSessionFolder by remember { mutableStateOf<String?>(null) }
    var showNew by remember { mutableStateOf(false) }
    var showAddFolder by remember { mutableStateOf(false) }
    var actionFor by remember { mutableStateOf<Session?>(null) }
    var message by remember { mutableStateOf<String?>(null) }
    val expanded = remember { mutableStateListOf<String>() }

    // Poll the list while on screen (only changes come back).
    LaunchedEffect(Unit) {
        store.loadModels()
        while (true) { store.refresh(); delay(5000) }
    }

    fun openSession(s: Session) {
        if (store.openMode.value == OpenMode.ClaudeApp && s.remoteId != null && s.remoteLive) {
            store.markSeen(s.id); openInClaude(ctx, s.remoteId, s.url)
        } else {
            open(Screen.Chat(s.id, s.title))
        }
    }

    suspend fun restart(s: Session, takeOver: Boolean) {
        try {
            val c = store.client ?: return
            val r = if (takeOver) c.takeOver(s.id) else c.resume(s.id)
            store.refresh()
            open(Screen.Chat(r.sessionId ?: s.id, s.title))
        } catch (e: Exception) { message = e.message }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(store.listing?.host?.takeIf { it.isNotEmpty() } ?: "RC Sessions", maxLines = 1, overflow = TextOverflow.Ellipsis) },
                actions = {
                    BadgedBox(badge = { if (store.unreadNotesCount > 0) Badge { Text("${store.unreadNotesCount}") } }) {
                        IconButton({ open(Screen.Notes) }) { Icon(Icons.Default.Notifications, "Notifications") }
                    }
                    IconButton({ newSessionFolder = null; showNew = true }) { Icon(Icons.Default.Edit, "New session") }
                    IconButton({ menuOpen = true }) { Icon(Icons.Default.FilterList, "View options") }
                    ViewMenu(store, menuOpen, { menuOpen = false }, open, onAddFolder = { showAddFolder = true })
                },
            )
        },
    ) { pad ->
        PullToRefreshBox(isRefreshing = store.isLoading, onRefresh = { scope.launch { store.refresh() } }, modifier = Modifier.padding(pad)) {
            LazyColumn(Modifier.fillMaxSize()) {
                item {
                    OutlinedTextField(search, { search = it }, placeholder = { Text("Search") }, singleLine = true,
                        leadingIcon = { Icon(Icons.Default.Search, null) },
                        modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp))
                }
                store.error?.let { e -> item { Text(e, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(16.dp, 4.dp)) } }
                if (store.showMacLoad.state.value) store.systemLoad?.let { l -> item { MacLoadRow(l) } }
                if (store.listing == null && store.error == null) item { Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() } }

                val row: LazyListScope.(List<SessionRef>, Boolean) -> Unit = { refs, showFolder ->
                    items(refs, key = { (if (showFolder) "x" else "") + it.folder.path + it.session.id }) { r ->
                        SessionRow(store, r.session, if (showFolder) r.folder.name else null, onClick = { openSession(r.session) }, onLong = { actionFor = r.session })
                    }
                }
                if (search.isBlank()) {
                    val pinned = store.pinnedSessions
                    if (pinned.isNotEmpty()) { header(store, PINNED, "Pinned", Icons.Default.PushPin, Color(0xFFE0B000), pinned.size); if (PINNED !in store.collapsed.state.value) row(pinned.map { it }, true) }
                    if (store.showRunningFolder.state.value) {
                        val running = store.runningSessions
                        if (running.isNotEmpty()) { header(store, RUNNING, "Running", Icons.Default.Bolt, Color(0xFFFF9500), running.size); if (RUNNING !in store.collapsed.state.value) row(running, true) }
                    }
                    if (store.showNewFolder.state.value) {
                        val unread = store.unreadSessions
                        if (unread.isNotEmpty()) { header(store, NEW, "New", Icons.Default.AutoAwesome, Color(0xFF8E5CF7), unread.size); if (NEW !in store.collapsed.state.value) row(unread, true) }
                    }
                }
                if (store.groupByFolder.state.value) {
                    store.folders(search).forEach { f ->
                        item(key = "f" + f.path) {
                            FolderHeader(store, f, onNew = { newSessionFolder = f.path; showNew = true })
                        }
                        if (f.path !in store.collapsed.state.value || search.isNotBlank()) {
                            val limit = if (f.path in expanded) Int.MAX_VALUE else 8
                            row(f.sessions.take(limit).map { SessionRef(it, f) }, false)
                            if (f.sessions.size > limit) item(key = "more" + f.path) {
                                TextButton({ expanded.add(f.path) }, Modifier.padding(start = 16.dp)) { Text("Show ${f.sessions.size - limit} more") }
                            }
                        }
                    }
                } else {
                    row(store.flatSessions(search), true)
                }
                item { Spacer(Modifier.height(80.dp)) }
            }
        }
    }

    actionFor?.let { s ->
        SessionActions(store, s, onDismiss = { actionFor = null }, open = open,
            restart = { takeOver -> scope.launch { restart(s, takeOver) } },
            stopBackground = { scope.launch { message = try { "Stopped ${store.client?.stopBackground(s.id)} background task(s)." } catch (e: Exception) { e.message } } })
    }
    if (showNew) NewSessionSheet(store, newSessionFolder, onDismiss = { showNew = false }) { r, title ->
        showNew = false
        scope.launch { store.refresh() }
        if (store.openMode.value == OpenMode.ClaudeApp && r.remoteId != null) openInClaude(ctx, r.remoteId, r.url)
        else r.sessionId?.let { open(Screen.Chat(it, title)) }
    }
    if (showAddFolder) AddFolderDialog(store) { showAddFolder = false }
    message?.let { m -> AlertDialog({ message = null }, confirmButton = { TextButton({ message = null }) { Text("OK") } }, text = { Text(m) }) }
}

private fun LazyListScope.header(store: SessionStore, key: String, title: String, icon: ImageVector, tint: Color, count: Int) {
    item(key = key) {
        Row(Modifier.fillMaxWidth().combinedClickableCompat { store.toggleCollapsed(key) }.padding(16.dp, 12.dp, 16.dp, 4.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Icon(icon, null, tint = tint, modifier = Modifier.size(18.dp))
            Spacer(Modifier.width(8.dp))
            Text(title, fontWeight = FontWeight.SemiBold, modifier = Modifier.weight(1f))
            Text("$count", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            Icon(if (key in store.collapsed.state.value) Icons.Default.ChevronRight else Icons.Default.ExpandMore, null)
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
private fun Modifier.combinedClickableCompat(onLong: (() -> Unit)? = null, onClick: () -> Unit) = this.combinedClickable(onLongClick = onLong, onClick = onClick)

@Composable
private fun FolderHeader(store: SessionStore, f: Folder, onNew: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    val hidden = store.isHidden(f)
    Row(Modifier.fillMaxWidth().alpha(if (hidden) 0.5f else 1f).combinedClickableCompat(onLong = { menu = true }) { store.toggleCollapsed(f.path) }
        .padding(start = 16.dp, top = 10.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(Icons.Default.Folder, null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(18.dp))
        Spacer(Modifier.width(8.dp))
        Text(f.name.ifEmpty { f.path }, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, false))
        if (f.served) { Spacer(Modifier.width(6.dp)); Icon(Icons.Default.CellTower, "rc server running", tint = Color(0xFF34C759), modifier = Modifier.size(16.dp)) }
        Spacer(Modifier.weight(1f))
        Text("${f.sessions.size}", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        IconButton(onNew) { Icon(Icons.Default.Add, "New session in ${f.name}") }
        Box {
            IconButton({ menu = true }) { Icon(Icons.Default.MoreVert, "Folder options") }
            DropdownMenu(menu, { menu = false }) {
                DropdownMenuItem({ Text("New session") }, { menu = false; onNew() })
                DropdownMenuItem({ Text(if (hidden) "Unhide folder" else "Hide folder") }, { menu = false; store.setHiddenFolder(f.path, !hidden) })
            }
        }
    }
}

@Composable
private fun SessionRow(store: SessionStore, s: Session, folderName: String?, onClick: () -> Unit, onLong: () -> Unit) {
    val unread = store.isUnread(s)
    Row(Modifier.fillMaxWidth().alpha(if (store.isHidden(s)) 0.5f else 1f).combinedClickableCompat(onLong = onLong, onClick = onClick)
        .padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        StatusDot(s, unread)
        Spacer(Modifier.width(10.dp))
        Column(Modifier.weight(1f)) {
            Text(s.title.ifEmpty { "Untitled" }, maxLines = 2, overflow = TextOverflow.Ellipsis,
                fontWeight = if (unread) FontWeight.SemiBold else FontWeight.Normal)
            val parts = listOfNotNull(folderName?.takeIf { it.isNotEmpty() }, statusLabel(s), relativeTime(s.lastActivityAt))
            Text(parts.joinToString(" · "), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
        }
        if (store.isPinned(s)) Icon(Icons.Default.PushPin, "Pinned", Modifier.size(14.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun StatusDot(s: Session, unread: Boolean) {
    val c = when {
        s.isWaiting -> Color(0xFFFF3B30)
        s.isBusy -> Color(0xFFFF9500)
        s.hasBackgroundTask -> Color(0xFF30B0C7)
        unread -> Color(0xFF8E5CF7)
        s.remoteLive -> Color(0xFF34C759)
        s.live -> Color(0xFF8E8E93)
        else -> Color.Transparent
    }
    Box(Modifier.size(10.dp).clip(CircleShape).background(c))
}

fun statusLabel(s: Session): String? = when {
    s.isWaiting -> "Needs input"
    s.isBusy -> "Working"
    s.hasBackgroundTask -> "Background task"
    s.remoteLive -> "Remote Control"
    s.heldOnMac -> "Open on Mac"
    s.remoteId == null -> "Mac only"
    else -> null
}

fun relativeTime(t: Instant?): String? {
    t ?: return null
    val d = Duration.between(t, Instant.now())
    return when {
        d.toMinutes() < 1 -> "now"
        d.toMinutes() < 60 -> "${d.toMinutes()}m"
        d.toHours() < 24 -> "${d.toHours()}h"
        else -> "${d.toDays()}d"
    }
}

@Composable
private fun MacLoadRow(l: SystemLoad) {
    val parts = listOfNotNull(
        l.cpu?.let { "CPU $it%" },
        "Mem ${l.memPercent}% (${"%.1f".format(l.memUsedGB)}/${l.memTotalGB} GB)",
        l.swapUsedGB?.takeIf { it > 0.05 }?.let { "Swap ${"%.1f".format(it)} GB" },
        "${l.claudeProcesses} Claude",
        l.simulators.takeIf { it > 0 }?.let { "$it sim" },
    )
    Text(parts.joinToString(" · "), style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.padding(horizontal = 16.dp, vertical = 2.dp))
}

@Composable
private fun ViewMenu(store: SessionStore, open: Boolean, dismiss: () -> Unit, nav: (Screen) -> Unit, onAddFolder: () -> Unit) {
    @Composable fun toggle(label: String, p: SessionStore.PrefState<Boolean>) =
        DropdownMenuItem({ Text(label) }, { p.value = !p.value }, trailingIcon = { Checkbox(p.state.value, null) })
    DropdownMenu(open, dismiss) {
        toggle("Group by folder", store.groupByFolder)
        DropdownMenuItem({ Text("Sort folders: ${store.folderSort.state.value.label}") }, {
            store.folderSort.value = if (store.folderSort.value == FolderSort.Alphabetical) FolderSort.Recent else FolderSort.Alphabetical
        })
        DropdownMenuItem({ Text("Open chats in: ${store.openMode.state.value.label}") }, {
            store.openMode.value = if (store.openMode.value == OpenMode.Native) OpenMode.ClaudeApp else OpenMode.Native
        })
        toggle("Show Running folder", store.showRunningFolder)
        toggle("Show New folder", store.showNewFolder)
        toggle("Show Mac load", store.showMacLoad)
        toggle("Unread only", store.unreadOnly)
        toggle("Show hidden", store.showHidden)
        toggle("Show Mac-only sessions", store.showMacOnly)
        val days = store.days.state.value
        DropdownMenuItem({ Text("Look back: ${lookBackLabel(days)}") }, {
            val opts = listOf(1, 3, 7, 14, 30, 0)
            store.days.value = opts[(opts.indexOf(days) + 1) % opts.size]
        })
        DropdownMenuItem({ Text("Mark all as read") }, { store.markAllSeen(); dismiss() })
        if (store.collapsed.state.value.isNotEmpty()) DropdownMenuItem({ Text("Expand all folders") }, { store.collapsed.value = emptySet(); dismiss() })
        HorizontalDivider()
        DropdownMenuItem({ Text("Add folder") }, { dismiss(); onAddFolder() })
        DropdownMenuItem({ Text("Usage") }, { dismiss(); nav(Screen.Usage) })
        DropdownMenuItem({ Text("Notifications") }, { dismiss(); nav(Screen.Notes) })
        DropdownMenuItem({ Text("Settings") }, { dismiss(); nav(Screen.Settings) })
    }
}

fun lookBackLabel(d: Int) = when (d) { 0 -> "All"; 1 -> "1 day"; 7 -> "Past week"; 30 -> "30 days"; else -> "$d days" }

@Composable
private fun SessionActions(store: SessionStore, s: Session, onDismiss: () -> Unit, open: (Screen) -> Unit,
                           restart: (Boolean) -> Unit, stopBackground: () -> Unit) {
    val ctx = LocalContext.current
    @Composable fun item(label: String, action: () -> Unit) = TextButton({ onDismiss(); action() }, Modifier.fillMaxWidth()) {
        Text(label, Modifier.fillMaxWidth())
    }
    AlertDialog(onDismiss, confirmButton = {}, dismissButton = { TextButton(onDismiss) { Text("Cancel") } },
        title = { Text(s.title, maxLines = 2, overflow = TextOverflow.Ellipsis) },
        text = {
            Column {
                item("Open in native view") { open(Screen.Chat(s.id, s.title)) }
                if (s.remoteId != null) {
                    item("Open in Claude") { store.markSeen(s.id); openInClaude(ctx, s.remoteId, s.url) }
                    if (s.url != null) item("Copy link") { copy(ctx, s.url) }
                }
                if (!s.live) item("Resume with Remote Control") { restart(false) }
                if (s.heldOnMac && !s.isBusy) item("Take over from the Mac") { restart(true) }
                if (s.hasBackgroundTask) item("Stop background tasks") { stopBackground() }
                item(if (store.isPinned(s)) "Unpin" else "Pin") { store.setPinned(listOf(s.id), !store.isPinned(s)) }
                if (store.isUnread(s)) item("Mark as read") { store.markSeen(s.id) } else item("Mark as unread") { store.markUnread(s.id) }
                item(if (store.isHidden(s)) "Unhide" else "Hide") { store.setHiddenSession(s.id, !store.isHidden(s)) }
            }
        })
}

fun copy(ctx: Context, text: String) {
    ctx.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("link", text))
    Toast.makeText(ctx, "Copied", Toast.LENGTH_SHORT).show()
}

@Composable
private fun AddFolderDialog(store: SessionStore, dismiss: () -> Unit) {
    var path by remember { mutableStateOf("~/") }
    var suggestions by remember { mutableStateOf<List<DirSuggestion>>(emptyList()) }
    var err by remember { mutableStateOf<String?>(null) }
    var missing by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    LaunchedEffect(path) { delay(250); suggestions = try { store.client?.suggestDirs(path) ?: emptyList() } catch (_: Exception) { emptyList() } }
    fun add(create: Boolean) = scope.launch {
        try { store.client?.addFolder(path, create); store.refresh(); dismiss() }
        catch (e: HelperError) { err = e.message; missing = e.missing } catch (e: Exception) { err = e.message }
    }
    AlertDialog(dismiss, title = { Text("Add folder") },
        confirmButton = { TextButton({ add(missing) }) { Text(if (missing) "Create and add" else "Add") } },
        dismissButton = { TextButton(dismiss) { Text("Cancel") } },
        text = {
            Column {
                OutlinedTextField(path, { path = it; missing = false; err = null }, singleLine = true, label = { Text("Folder on the Mac") })
                suggestions.take(6).forEach { d -> TextButton({ path = d.path + "/" }) { Text(d.path, Modifier.fillMaxWidth()) } }
                err?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
        })
}

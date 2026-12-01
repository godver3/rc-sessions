package dev.rcsessions.app.ui

import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.rcsessions.app.*
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.util.UUID

private data class Outgoing(val id: String = UUID.randomUUID().toString(), val text: String, val images: List<ByteArray>,
                            val failed: Boolean = false, val sent: Boolean = false)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ChatScreen(store: SessionStore, id: String, title: String, onBack: () -> Unit, onRestart: (String) -> Unit) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    val items = remember { mutableStateListOf<ChatItem>() }
    var loaded by remember { mutableStateOf(false) }
    var pending by remember { mutableStateOf<PendingPrompt?>(null) }
    var waiting by remember { mutableStateOf<String?>(null) }
    var screen by remember { mutableStateOf<String?>(null) }
    var menu by remember { mutableStateOf<TerminalMenu?>(null) }
    var form by remember { mutableStateOf<TerminalForm?>(null) }
    var model by remember { mutableStateOf<String?>(null) }
    var effort by remember { mutableStateOf<String?>(null) }
    var nudge by remember { mutableIntStateOf(0) }
    var error by remember { mutableStateOf<String?>(null) }
    var showKeys by remember { mutableStateOf(false) }
    var topMenu by remember { mutableStateOf(false) }
    var pickModel by remember { mutableStateOf(false) }
    var pickEffort by remember { mutableStateOf(false) }
    val outbox = remember { mutableStateListOf<Outgoing>() }
    val expanded = remember { mutableStateMapOf<Int, Boolean>() }
    val session = store.session(id)
    val list = rememberLazyListState()

    DisposableEffect(id) {
        MainActivity.viewingSessionId = id; store.viewingSessionId = id
        onDispose { MainActivity.viewingSessionId = null; store.viewingSessionId = null; store.markSeen(id) }
    }

    // Poll the transcript (only new items after `since`), faster while working or waiting.
    LaunchedEffect(id) {
        val client = store.client ?: return@LaunchedEffect
        var since = 0
        var lastList = 0L
        while (true) {
            try {
                val page = client.transcript(id, since)
                if (page.items.isNotEmpty()) {
                    items.addAll(page.items)
                    store.markSeen(id, force = false)
                    // Drop outgoing bubbles that now appear in the transcript.
                    val texts = page.items.filter { it.role == "user" }.map { it.text.trim() }
                    outbox.removeAll { o -> o.sent && texts.any { t -> t.contains(o.text.trim()) || o.text.isBlank() } }
                }
                pending = page.pending; waiting = page.waiting; screen = page.screen; menu = page.menu; form = page.form
                page.model?.let { model = it }; page.effort?.let { effort = it }
                since = maxOf(since, page.items.lastOrNull()?.seq ?: since, page.total)
                loaded = true
            } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (_: Exception) {}
            val busy = store.session(id)?.isBusy == true || pending != null || waiting != null
            val start = nudge
            repeat(if (busy) 6 else 12) { if (nudge == start) delay(250) }
            if (System.currentTimeMillis() - lastList > (if (busy) 2000 else 10000)) { lastList = System.currentTimeMillis(); store.refresh() }
        }
    }

    // Follow new messages when already near the bottom.
    val count = items.size + outbox.size
    var settled by remember { mutableStateOf(false) }
    LaunchedEffect(count) {
        if (count == 0) return@LaunchedEffect
        if (!settled) {
            // First load: rows measure as they appear, so jump to the end a few times while they settle.
            repeat(4) { list.scrollToItem(list.layoutInfo.totalItemsCount.coerceAtLeast(1) - 1); delay(120) }
            settled = true
        } else {
            val last = list.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: 0
            if (last >= list.layoutInfo.totalItemsCount - 4) list.animateScrollToItem(list.layoutInfo.totalItemsCount - 1)
        }
    }

    suspend fun key(k: String) {
        try { store.client?.sendKey(id, k) } catch (e: Exception) { error = e.message }
        nudge++
    }
    suspend fun deliver(o: Outgoing) {
        try {
            store.client?.sendMessage(id, o.text, o.images)
            val i = outbox.indexOfFirst { it.id == o.id }; if (i >= 0) outbox[i] = o.copy(sent = true, failed = false)
        } catch (e: Exception) {
            val i = outbox.indexOfFirst { it.id == o.id }; if (i >= 0) outbox[i] = o.copy(failed = true)
            error = e.message
        }
        nudge++
    }
    suspend fun restart(takeOver: Boolean) {
        try {
            val c = store.client ?: return
            val r = if (takeOver) c.takeOver(id) else c.resume(id)
            store.refresh()
            r.sessionId?.takeIf { it != id }?.let(onRestart) ?: run { nudge++ }
        } catch (e: Exception) { error = e.message }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                navigationIcon = { BackButton(onBack) },
                title = {
                    Column {
                        Text(session?.title ?: title, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.titleMedium)
                        val sub = listOfNotNull(session?.let { statusLabel(it) }, store.modelLabel(model), effort).joinToString(" · ")
                        if (sub.isNotEmpty()) Text(sub, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                },
                actions = {
                    IconButton({ topMenu = true }) { Icon(Icons.Default.MoreVert, "Chat options") }
                    DropdownMenu(topMenu, { topMenu = false }) {
                        val s = session
                        if (s?.remoteId != null) {
                            DropdownMenuItem({ Text("Open in Claude") }, { topMenu = false; openInClaude(ctx, s.remoteId, s.url) })
                            s.url?.let { u -> DropdownMenuItem({ Text("Copy link") }, { topMenu = false; copy(ctx, u) }) }
                        }
                        if (s != null) DropdownMenuItem({ Text(if (store.isPinned(s)) "Unpin" else "Pin") }, { topMenu = false; store.setPinned(listOf(s.id), !store.isPinned(s)) })
                        if (s?.hasBackgroundTask == true) DropdownMenuItem({ Text("Stop background tasks") }, {
                            topMenu = false
                            scope.launch { error = try { "Stopped ${store.client?.stopBackground(id)} background task(s)." } catch (e: Exception) { e.message } }
                        })
                        if (s?.canType == true) {
                            DropdownMenuItem({ Text("Interrupt (Esc)") }, { topMenu = false; scope.launch { key("esc") } })
                            DropdownMenuItem({ Text("Model: ${store.modelLabel(model) ?: "?"}") }, { topMenu = false; pickModel = true }, enabled = s.isBusy.not())
                            DropdownMenuItem({ Text("Effort: ${effort ?: "?"}") }, { topMenu = false; pickEffort = true }, enabled = s.isBusy.not())
                            DropdownMenuItem({ Text(if (showKeys) "Hide keys" else "Show keys") }, { topMenu = false; showKeys = !showKeys })
                        }
                    }
                },
            )
        },
        bottomBar = {
            Column(Modifier.background(MaterialTheme.colorScheme.surface).navigationBarsPadding().imePadding().animateContentSize()) {
                HorizontalDivider()
                val p = pending
                val f = form
                val m = menu
                when {
                    p != null && p.kind == "permission" -> PermissionCard(p) { d ->
                        scope.launch { try { store.client?.answerPermission(id, d) } catch (e: Exception) { error = e.message }; nudge++ }
                    }
                    p != null && p.kind == "question" -> QuestionCard(p) { a ->
                        scope.launch { try { store.client?.answer(id, a) } catch (e: Exception) { error = e.message }; nudge++ }
                    }
                    f != null -> FormCard(f,
                        press = { row, k -> scope.launch { try { form = store.client?.pressForm(id, row, k) } catch (e: Exception) { error = e.message }; nudge++ } },
                        cancel = { scope.launch { key("esc") } })
                    m != null -> MenuCard(m, screen,
                        press = { k -> scope.launch { key(k) } },
                        typeText = { t -> scope.launch { try { store.client?.sendRaw(id, t) } catch (e: Exception) { error = e.message }; nudge++ } })
                    waiting != null && screen != null -> TerminalCard(waiting!!, screen!!)
                }
                if (session?.canType == true) {
                    if (showKeys) KeyRow { k -> scope.launch { key(k) } }
                    Composer(busy = session.isBusy, onStop = { scope.launch { key("esc") } }) { text, images ->
                        val o = Outgoing(text = text, images = images)
                        outbox.add(o)
                        scope.launch { deliver(o) }
                    }
                } else if (loaded) {
                    ReadOnlyBar(session,
                        takeOver = { scope.launch { restart(true) } },
                        resume = { scope.launch { restart(false) } },
                        openClaude = { session?.remoteId?.let { openInClaude(ctx, it, session.url) } })
                }
            }
        },
    ) { pad ->
        LazyColumn(state = list, modifier = Modifier.padding(pad).fillMaxSize(), contentPadding = PaddingValues(14.dp, 12.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)) {
            if (!loaded) item { Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() } }
            else if (items.isEmpty()) item { Text("No messages yet.", color = MaterialTheme.colorScheme.onSurfaceVariant) }
            items(items, key = { it.seq }) { item ->
                ChatItemView(store, item, expanded[item.seq] == true) { expanded[item.seq] = expanded[item.seq] != true }
            }
            items(outbox, key = { it.id }) { o ->
                Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.End) {
                    UserBubble(o.text + if (o.images.isNotEmpty()) "\n[${o.images.size} image(s)]" else "")
                    Row {
                        Text(if (o.failed) "Not sent" else if (o.sent) "Sent" else "Sending…", style = MaterialTheme.typography.labelSmall,
                            color = if (o.failed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)
                        if (o.failed) {
                            TextButton({ scope.launch { deliver(o) } }) { Text("Retry") }
                            TextButton({ outbox.remove(o) }) { Text("Discard") }
                        }
                    }
                }
            }
            if (session?.isBusy == true) item {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp); Spacer(Modifier.width(8.dp))
                    Text("Working…", style = MaterialTheme.typography.bodySmall)
                }
            }
            item { Spacer(Modifier.height(4.dp)) }
        }
    }

    if (pickModel) ChoiceDialog("Model", store.models.map { it.id to it.label }, model, { pickModel = false }) { m ->
        scope.launch { try { store.client?.setModel(id, m); model = m } catch (e: Exception) { error = e.message }; nudge++ }
    }
    if (pickEffort) ChoiceDialog("Effort", store.efforts.map { it to it }, effort, { pickEffort = false }) { e ->
        scope.launch { try { store.client?.setEffort(id, e); effort = e } catch (x: Exception) { error = x.message }; nudge++ }
    }
    error?.let { e -> AlertDialog({ error = null }, confirmButton = { TextButton({ error = null }) { Text("OK") } }, text = { Text(e) }) }
}

@Composable
private fun ChoiceDialog(title: String, options: List<Pair<String, String>>, current: String?, dismiss: () -> Unit, pick: (String) -> Unit) {
    AlertDialog(dismiss, title = { Text(title) }, confirmButton = {}, dismissButton = { TextButton(dismiss) { Text("Cancel") } }, text = {
        Column {
            options.forEach { (v, l) ->
                Row(Modifier.fillMaxWidth().clickable { dismiss(); pick(v) }.padding(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    RadioButton(v == current, null); Spacer(Modifier.width(8.dp)); Text(l)
                }
            }
        }
    })
}

@Composable
private fun ReadOnlyBar(s: Session?, takeOver: () -> Unit, resume: () -> Unit, openClaude: () -> Unit) {
    val reason = when {
        s == null -> "Read-only: this session isn't in the current list."
        s.heldOnMac -> if (s.isBusy) "Open on the Mac and working. Take over once it's idle." else "Read-only: open in another app on the Mac. Take over to reply from here."
        s.remoteLive -> "Read-only here: this session wasn't started by RC Sessions. Reply in the Claude app."
        else -> "Read-only: not running. Resume to continue it from here."
    }
    Column(Modifier.padding(12.dp)) {
        Text(reason, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (s != null && s.heldOnMac) Button(takeOver, enabled = !s.isBusy) { Text("Take over") }
            else if (s == null || !s.live) Button(resume) { Text("Resume here") }
            if (s?.remoteId != null && s.remoteLive) OutlinedButton(openClaude) { Text("Open in Claude") }
        }
    }
}

@Composable
private fun KeyRow(send: (String) -> Unit) {
    Row(Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 8.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        listOf("Esc" to "esc", "↵" to "enter", "↑" to "up", "↓" to "down", "←" to "left", "→" to "right", "Space" to "space",
            "⇥" to "tab", "1" to "1", "2" to "2", "3" to "3", "⇧⇥ mode" to "shiftTab", "⌃C" to "ctrlC").forEach { (l, k) ->
            OutlinedButton({ send(k) }, contentPadding = PaddingValues(10.dp, 0.dp)) { Text(l, fontFamily = FontFamily.Monospace, fontSize = 13.sp) }
        }
    }
}

@Composable
private fun Composer(busy: Boolean, onStop: () -> Unit, send: (String, List<ByteArray>) -> Unit) {
    var text by remember { mutableStateOf("") }
    val attachments = remember { mutableStateListOf<Attachment>() }
    Column(Modifier.padding(8.dp)) {
        AttachmentStrip(attachments)
        Row(verticalAlignment = Alignment.Bottom) {
            AttachButton { attachments.addAll(it) }
            OutlinedTextField(text, { text = it }, Modifier.weight(1f), placeholder = { Text("Message") }, maxLines = 6)
            if (busy && text.isBlank() && attachments.isEmpty()) {
                IconButton(onStop) { Icon(Icons.Default.StopCircle, "Interrupt") }
            } else {
                IconButton({
                    send(text.trim(), attachments.map { it.jpeg }); text = ""; attachments.clear()
                }, enabled = text.isNotBlank() || attachments.isNotEmpty()) { Icon(Icons.AutoMirrored.Filled.Send, "Send") }
            }
        }
    }
}

@Composable
fun UserBubble(text: String) {
    Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.CenterEnd) {
        Text(text, Modifier.widthIn(max = 320.dp).clip(RoundedCornerShape(16.dp)).background(MaterialTheme.colorScheme.primaryContainer).padding(12.dp, 8.dp))
    }
}

@Composable
private fun ChatItemView(store: SessionStore, item: ChatItem, expanded: Boolean, toggle: () -> Unit) {
    when {
        item.kind == "image" && item.src != null -> RemoteImage(store, item.src)
        item.kind == "video" && item.src != null -> RemoteVideo(store, item.src, item.poster)
        item.role == "user" && item.kind == "text" -> Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.End) {
            UserBubble(item.text)
            if (item.queued == true) Text("Queued", style = MaterialTheme.typography.labelSmall)
            item.images?.forEach { RemoteImage(store, it) }
        }
        item.kind == "tool" -> Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).clickable(onClick = toggle)
            .background(MaterialTheme.colorScheme.surfaceVariant).padding(8.dp, 6.dp)) {
            Text(item.name ?: "Tool", fontWeight = FontWeight.SemiBold, fontSize = 13.sp)
            Spacer(Modifier.width(6.dp))
            Text(item.text, fontFamily = FontFamily.Monospace, fontSize = 12.sp, maxLines = if (expanded) Int.MAX_VALUE else 2, overflow = TextOverflow.Ellipsis)
        }
        item.kind == "result" -> if (item.text.isNotBlank()) Text(item.text, Modifier.fillMaxWidth().clickable(onClick = toggle).padding(start = 8.dp),
            fontFamily = FontFamily.Monospace, fontSize = 11.sp, maxLines = if (expanded) Int.MAX_VALUE else 3, overflow = TextOverflow.Ellipsis,
            color = if (item.error == true) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)
        else -> Column {
            Markdown(item.text)
            item.images?.forEach { RemoteImage(store, it) }
        }
    }
}

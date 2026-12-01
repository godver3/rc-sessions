package dev.rcsessions.app.ui

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import dev.rcsessions.app.BuildConfig
import dev.rcsessions.app.SessionStore
import kotlinx.coroutines.launch

val Accent = Color(0xFFD97757)

/** Screens stacked above the session list. */
sealed interface Screen {
    data class Chat(val id: String, val title: String) : Screen
    data object Settings : Screen
    data object Usage : Screen
    data object Notes : Screen
}

@Composable
fun AppRoot(store: SessionStore) {
    val dark = isSystemInDarkTheme()
    val scheme = if (dark) darkColorScheme(primary = Accent, secondary = Accent) else lightColorScheme(primary = Accent, secondary = Accent)
    MaterialTheme(colorScheme = scheme) {
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
            if (!store.isConfigured) {
                SettingsScreen(store, onClose = null)
                return@Surface
            }
            val stack = remember { mutableStateListOf<Screen>() }
            LaunchedEffect(store.openFromNotification) {
                store.openFromNotification?.let { id ->
                    stack.removeAll { it is Screen.Chat }
                    stack.add(Screen.Chat(id, store.session(id)?.title ?: "Chat"))
                    store.openFromNotification = null
                }
            }
            LaunchedEffect(store.openNotesFromNotification) {
                if (store.openNotesFromNotification) { stack.add(Screen.Notes); store.openNotesFromNotification = false }
            }
            BackHandler(enabled = stack.isNotEmpty()) { stack.removeAt(stack.lastIndex) }
            when (val top = stack.lastOrNull()) {
                null -> ListScreen(store, open = { stack.add(it) })
                is Screen.Chat -> key(top.id) {
                    ChatScreen(store, top.id, top.title, onBack = { stack.removeAt(stack.lastIndex) },
                        onRestart = { newId -> stack[stack.lastIndex] = Screen.Chat(newId, top.title) })
                }
                Screen.Settings -> SettingsScreen(store, onClose = { stack.removeAt(stack.lastIndex) })
                Screen.Usage -> UsageScreen(store, onBack = { stack.removeAt(stack.lastIndex) })
                Screen.Notes -> NotesScreen(store, onBack = { stack.removeAt(stack.lastIndex) })
            }
        }
    }
}

/** Opens a claude.ai session in the Claude app (`claude://code/session_…`), falling back to the web. */
fun openInClaude(ctx: Context, remoteId: String, web: String?) {
    val app = Intent(Intent.ACTION_VIEW, Uri.parse("claude://code/$remoteId")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
    try { ctx.startActivity(app); return } catch (_: ActivityNotFoundException) {}
    openUrl(ctx, web ?: "https://claude.ai/code/$remoteId")
}

fun openUrl(ctx: Context, url: String) {
    try { ctx.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) } catch (_: Exception) {}
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(store: SessionStore, onClose: (() -> Unit)?) {
    var server by remember { mutableStateOf(store.server) }
    var token by remember { mutableStateOf(store.token) }
    var testResult by remember { mutableStateOf<String?>(null) }
    val scope = rememberCoroutineScope()
    Scaffold(topBar = {
        TopAppBar(title = { Text(if (onClose == null) "Set up RC Sessions" else "Settings") },
            navigationIcon = { if (onClose != null) BackButton(onClose) })
    }) { pad ->
        Column(Modifier.padding(pad).padding(16.dp).verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text("Point the app at the RC Sessions helper on your Mac. Open the rcsessions://configure link the helper prints on this phone, or type the details here.",
                style = MaterialTheme.typography.bodyMedium)
            OutlinedTextField(server, { server = it }, label = { Text("Server (host:4748)") }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
            OutlinedTextField(token, { token = it }, label = { Text("Token") }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                visualTransformation = PasswordVisualTransformation())
            Button(onClick = { store.saveSettings(server, token); onClose?.invoke() }, enabled = server.isNotBlank() && token.isNotBlank()) { Text("Save") }
            store.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            if (onClose != null) {
                HorizontalDivider()
                Text("Defaults for new sessions", style = MaterialTheme.typography.titleSmall)
                ModelPicker(store, store.defaultModel.state.value) { store.defaultModel.value = it }
                EffortPicker(store, store.defaultEffort.state.value) { store.defaultEffort.value = it }
                OptionPicker("Open chats in", dev.rcsessions.app.OpenMode.entries.map { it.name to it.label },store.openMode.state.value.name) { n ->
                    store.openMode.value = dev.rcsessions.app.OpenMode.valueOf(n)
                }
                HorizontalDivider()
                Text("Notifications", style = MaterialTheme.typography.titleSmall)
                if (!BuildConfig.HAS_FCM) {
                    Text("This build has no Firebase config, so push notifications are off. See android/README.md to turn them on.",
                        style = MaterialTheme.typography.bodySmall)
                } else {
                    SwitchRow("When a session finishes", store.notifyFinished.state.value) { store.notifyFinished.value = it }
                    SwitchRow("When a session needs input", store.notifyWaiting.state.value) { store.notifyWaiting.value = it }
                    when (store.pushConfiguredOnMac) {
                        false -> Text("The Mac has no FCM service account yet (helper/fcm.json).", style = MaterialTheme.typography.bodySmall)
                        else -> {}
                    }
                    store.notificationError?.let { Text(it, color = MaterialTheme.colorScheme.error) }
                    OutlinedButton(onClick = {
                        scope.launch { testResult = try { store.sendTestNotification(); "Sent." } catch (e: Exception) { e.message } }
                    }) { Text("Send test notification") }
                    testResult?.let { Text(it, style = MaterialTheme.typography.bodySmall) }
                }
            }
        }
    }
}

@Composable
fun SwitchRow(label: String, value: Boolean, onChange: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = androidx.compose.ui.Alignment.CenterVertically) {
        Text(label, Modifier.weight(1f)); Switch(value, onChange)
    }
}

@Composable
fun BackButton(onClick: () -> Unit) {
    IconButton(onClick) { Icon(androidx.compose.material.icons.Icons.AutoMirrored.Filled.ArrowBack, "Back") }
}

/** A labelled dropdown over (value, label) pairs. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun OptionPicker(label: String, options: List<Pair<String, String>>, selected: String, onSelect: (String) -> Unit) {
    var open by remember { mutableStateOf(false) }
    ExposedDropdownMenuBox(open, { open = it }) {
        OutlinedTextField(options.firstOrNull { it.first == selected }?.second ?: selected, {}, readOnly = true, label = { Text(label) },
            trailingIcon = { ExposedDropdownMenuDefaults.TrailingIcon(open) },
            modifier = Modifier.menuAnchor(MenuAnchorType.PrimaryNotEditable).fillMaxWidth())
        ExposedDropdownMenu(open, { open = false }) {
            options.forEach { (v, l) -> DropdownMenuItem(text = { Text(l) }, onClick = { onSelect(v); open = false }) }
        }
    }
}

@Composable
fun ModelPicker(store: SessionStore, selected: String, onSelect: (String) -> Unit) {
    LaunchedEffect(Unit) { store.loadModels() }
    OptionPicker("Model", listOf("" to store.macDefaultLabel) + store.models.map { it.id to it.label }, selected, onSelect)
}

@Composable
fun EffortPicker(store: SessionStore, selected: String, onSelect: (String) -> Unit) {
    OptionPicker("Effort", listOf("" to store.macDefaultEffortLabel) + store.efforts.map { it to it }, selected, onSelect)
}

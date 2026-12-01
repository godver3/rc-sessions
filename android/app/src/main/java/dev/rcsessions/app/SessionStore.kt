package dev.rcsessions.app

import android.app.Application
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.edit
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import java.io.File
import java.time.Instant

enum class OpenMode(val label: String) { Native("Native view"), ClaudeApp("Claude app") }
enum class FolderSort(val label: String) { Alphabetical("Name"), Recent("Recent activity") }

data class SessionRef(val session: Session, val folder: Folder)

/** App state: settings, the session listing, models, usage and notes. Mirrors the iOS SessionStore. */
class SessionStore(app: Application) : AndroidViewModel(app) {
    private val prefs = app.getSharedPreferences("settings", 0)
    private val secure = SecureToken(app)
    private val cacheFile = File(app.cacheDir, "listing.json")

    var server by mutableStateOf(prefs.getString("server", "") ?: "")
        private set
    var token by mutableStateOf(secure.token)
        private set

    var listing by mutableStateOf<Listing?>(null); private set
    var systemLoad by mutableStateOf<SystemLoad?>(null); private set
    var error by mutableStateOf<String?>(null); private set
    var isLoading by mutableStateOf(false); private set
    private var listingRev: String? = null
    private var listingQuery: String? = null

    private fun <T> pref(key: String, value: T, save: (String, T) -> Unit) = PrefState(key, value, save)
    inner class PrefState<T>(private val key: String, initial: T, private val save: (String, T) -> Unit) {
        var state = mutableStateOf(initial)
        var value: T
            get() = state.value
            set(v) { state.value = v; save(key, v) }
    }
    private val bool = { k: String, v: Boolean -> prefs.edit { putBoolean(k, v) } }
    private val str = { k: String, v: String -> prefs.edit { putString(k, v) } }
    private val set = { k: String, v: Set<String> -> prefs.edit { putStringSet(k, v) } }

    /** Look-back in days; 0 shows every chat. Default a week, like iOS. */
    val days = pref("days", prefs.getInt("days", 7)) { k, v -> prefs.edit { putInt(k, v) } }
    val groupByFolder = pref("groupByFolder", prefs.getBoolean("groupByFolder", true), bool)
    val openMode = pref("openMode", OpenMode.entries.firstOrNull { it.name == prefs.getString("openMode", "") } ?: OpenMode.Native) { k, v -> str(k, v.name) }
    val folderSort = pref("folderSort", FolderSort.entries.firstOrNull { it.name == prefs.getString("folderSort", "") } ?: FolderSort.Alphabetical) { k, v -> str(k, v.name) }
    val showMacOnly = pref("showMacOnly", prefs.getBoolean("showMacOnly", true), bool)
    val showRunningFolder = pref("showRunningFolder", prefs.getBoolean("showRunningFolder", true), bool)
    val showNewFolder = pref("showNewFolder", prefs.getBoolean("showNewFolder", true), bool)
    val showMacLoad = pref("showMacLoad", prefs.getBoolean("showMacLoad", true), bool)
    val unreadOnly = pref("unreadOnly", prefs.getBoolean("unreadOnly", false), bool)
    val showHidden = pref("showHidden", prefs.getBoolean("showHidden", false), bool)
    val collapsed = pref("collapsed", prefs.getStringSet("collapsed", emptySet())!!.toSet(), set)
    val hidden = pref("hidden", prefs.getStringSet("hidden", emptySet())!!.toSet(), set)
    val hiddenSessions = pref("hiddenSessions", prefs.getStringSet("hiddenSessions", emptySet())!!.toSet(), set)
    /** Pinned ids in pin order (stored newline-joined to keep the order). */
    val pinned = pref("pinned", (prefs.getString("pinned", "") ?: "").split("\n").filter { it.isNotEmpty() }) { k, v -> str(k, v.joinToString("\n")) }
    val defaultModel = pref("defaultModel", prefs.getString("defaultModel", "") ?: "", str)
    val defaultEffort = pref("defaultEffort", prefs.getString("defaultEffort", "") ?: "", str)
    val notifyFinished = pref("notifyFinished", prefs.getBoolean("notifyFinished", true)) { k, v -> bool(k, v); registerPush() }
    val notifyWaiting = pref("notifyWaiting", prefs.getBoolean("notifyWaiting", true)) { k, v -> bool(k, v); registerPush() }

    /** When each session was last opened (epoch seconds), for unread tracking. */
    private var seen by mutableStateOf(prefs.getString("seen", "")!!.split("\n").mapNotNull {
        val p = it.split("="); if (p.size == 2) p[0] to (p[1].toDoubleOrNull() ?: 0.0) else null
    }.toMap())
    /** Sessions never opened count as read up to first launch, so they don't all start unread. */
    private val seenBaseline: Double = prefs.getString("seenBaseline", null)?.toDoubleOrNull()
        ?: (System.currentTimeMillis() / 1000.0).also { b -> prefs.edit { putString("seenBaseline", b.toString()) } }
    private fun saveSeen(m: Map<String, Double>) { seen = m; prefs.edit { putString("seen", m.entries.joinToString("\n") { "${it.key}=${it.value}" }) } }
    private var knownFolders: Map<String, String> = prefs.getString("knownFolders", "")!!.split("\n").mapNotNull {
        val i = it.indexOf('\t'); if (i > 0) it.substring(0, i) to it.substring(i + 1) else null
    }.toMap()

    var models by mutableStateOf<List<ModelInfo>>(emptyList()); private set
    var macDefaultModel by mutableStateOf<String?>(null); private set
    var efforts by mutableStateOf(listOf("low", "medium", "high", "xhigh", "max")); private set
    var macDefaultEffort by mutableStateOf<String?>(null); private set
    var usage by mutableStateOf<UsageReport?>(prefs.getString("usage", null)?.let { try { json.decodeFromString(UsageReport.serializer(), it) } catch (_: Exception) { null } }); private set
    var usageLoading by mutableStateOf(false); private set
    var usageError by mutableStateOf<String?>(null); private set
    var notes by mutableStateOf<List<Note>>(emptyList()); private set
    var notesSeenAt by mutableStateOf(prefs.getLong("notesSeenAt", System.currentTimeMillis())); private set
    var pushConfiguredOnMac by mutableStateOf<Boolean?>(null); private set
    var notificationError by mutableStateOf<String?>(null)
    /** Set when a notification is tapped; the list opens that chat / the notes list. */
    var openFromNotification by mutableStateOf<String?>(null)
    var openNotesFromNotification by mutableStateOf(false)
    /** The chat on screen. */
    var viewingSessionId: String? = null

    init {
        try { listing = json.decodeFromString(Listing.serializer(), cacheFile.readText()); listing?.let { remember(it); systemLoad = it.system } } catch (_: Exception) {}
        prefs.getString("models", null)?.let { try { applyModels(json.decodeFromString(ModelsResponse.serializer(), it)) } catch (_: Exception) {} }
    }

    val client: HelperClient? get() = HelperClient.from(server, token)
    val isConfigured get() = client != null && token.isNotEmpty()

    fun saveSettings(server: String, token: String) {
        this.server = server.trim(); this.token = token.trim()
        prefs.edit { putString("server", this@SessionStore.server) }
        secure.token = this.token
        listingRev = null; listingQuery = null
        viewModelScope.launch { refresh(); loadModels(); registerPush() }
    }

    /** Handles `rcsessions://configure?server=…&token=…`. */
    fun configure(uri: Uri): Boolean {
        if (uri.scheme != "rcsessions" || uri.host != "configure") return false
        saveSettings(uri.getQueryParameter("server") ?: server, uri.getQueryParameter("token") ?: token)
        return true
    }

    private fun remember(l: Listing) {
        val k = knownFolders.toMutableMap(); l.folders.forEach { k[it.path] = it.name }
        if (k != knownFolders) { knownFolders = k; prefs.edit { putString("knownFolders", k.entries.joinToString("\n") { "${it.key}\t${it.value}" }) } }
    }

    suspend fun refresh() {
        val c = client ?: return
        if (isLoading) return
        isLoading = true
        try {
            val query = "${days.value}|${pinned.value.sorted().joinToString(",")}"
            val since = if (query == listingQuery) listingRev else null
            val r = c.listing(days.value, pinned.value, since)
            if (systemLoad != r.system) systemLoad = r.system
            val cur = listing
            val fresh = if (r.delta == true && cur != null) cur.merging(r) else r
            listingRev = r.rev; listingQuery = query
            if (cur?.folders != fresh.folders || cur.host != fresh.host) {
                listing = fresh; remember(fresh)
                try { cacheFile.writeText(json.encodeToString(Listing.serializer(), fresh)) } catch (_: Exception) {}
            }
            error = null
            loadNotes()
        } catch (e: CancellationException) { throw e } catch (e: Exception) {
            error = e.message ?: e.toString()
        } finally { isLoading = false }
    }

    suspend fun loadModels() {
        val c = client ?: return
        try {
            val r = c.models(); applyModels(r)
            prefs.edit { putString("models", json.encodeToString(ModelsResponse.serializer(), r)) }
        } catch (_: Exception) {}
    }
    private fun applyModels(r: ModelsResponse) {
        models = r.models; macDefaultModel = r.macDefault
        r.efforts?.takeIf { it.isNotEmpty() }?.let { efforts = it }
        macDefaultEffort = r.macDefaultEffort
    }
    val macDefaultLabel get() = macDefaultModel?.let { "Mac default (${modelLabel(it)})" } ?: "Mac default"
    val macDefaultEffortLabel get() = macDefaultEffort?.let { "Mac default ($it)" } ?: "Mac default"
    fun modelLabel(id: String?): String? = id?.let { models.firstOrNull { m -> m.id == id }?.label ?: id.removePrefix("claude-") }

    suspend fun loadUsage(force: Boolean = false) {
        val c = client ?: return
        if (usageLoading) return
        usageLoading = true
        try {
            if (usage == null && !force) storeUsage(c.usage(false))
            val age = usage?.fetchedAt?.let { parseTime(it) }?.let { Instant.now().epochSecond - it.epochSecond } ?: Long.MAX_VALUE
            if (force || age > 60) storeUsage(c.usage(true))
            usageError = null
        } catch (e: CancellationException) { throw e } catch (e: Exception) { usageError = e.message } finally { usageLoading = false }
    }
    private fun storeUsage(r: UsageReport) { usage = r; prefs.edit { putString("usage", json.encodeToString(UsageReport.serializer(), r)) } }

    suspend fun loadNotes() { client?.let { c -> try { notes = c.notes() } catch (_: Exception) {} } }
    fun deleteNote(n: Note) { notes = notes - n; viewModelScope.launch { try { client?.deleteNotes(n.id) } catch (_: Exception) {} } }
    fun clearNotes() { notes = emptyList(); viewModelScope.launch { try { client?.deleteNotes() } catch (_: Exception) {} } }
    fun markNotesSeen() { notesSeenAt = System.currentTimeMillis(); prefs.edit { putLong("notesSeenAt", notesSeenAt) } }
    val unreadNotesCount get() = notes.count { (parseTime(it.createdAt)?.toEpochMilli() ?: 0) > notesSeenAt }

    // Push (FCM, optional)
    fun registerPush() {
        viewModelScope.launch {
            val c = client ?: return@launch
            pushConfiguredOnMac = try { c.notificationsConfigured() } catch (_: Exception) { null }
            val t = Push.token(getApplication()) ?: return@launch
            try { pushConfiguredOnMac = c.registerDevice(t, notifyFinished.value, notifyWaiting.value); notificationError = null }
            catch (e: Exception) { notificationError = e.message }
        }
    }
    suspend fun sendTestNotification() {
        val t = Push.token(getApplication()) ?: throw HelperError("This phone isn't registered for notifications (no Firebase config in this build, or permission denied).")
        client?.testNotification(t)
    }

    fun session(id: String): Session? = listing?.folders?.firstNotNullOfOrNull { f -> f.sessions.firstOrNull { it.id == id } }

    // Unread
    fun isUnread(s: Session): Boolean {
        val a = s.lastActivityAt?.epochSecond?.toDouble() ?: return false
        if (s.isRunning) return false
        return a > (seen[s.id] ?: seenBaseline) + 1
    }
    fun markSeen(id: String, force: Boolean = true) {
        val now = System.currentTimeMillis() / 1000.0
        if (!force && (seen[id]?.let { now - it < 30 } == true)) return
        saveSeen(seen + (id to now))
    }
    fun markUnread(id: String) = saveSeen(seen + (id to 0.0))
    fun markAllSeen() {
        val now = System.currentTimeMillis() / 1000.0
        saveSeen(seen + (listing?.folders ?: emptyList()).flatMap { f -> f.sessions.map { it.id to now } })
    }

    fun isHidden(f: Folder) = f.path in hidden.value
    fun isHidden(s: Session) = s.id in hiddenSessions.value
    fun isPinned(s: Session) = s.id in pinned.value
    fun setPinned(ids: Collection<String>, pin: Boolean) {
        pinned.value = if (pin) pinned.value + ids.filter { it !in pinned.value } else pinned.value.filter { it !in ids }
        if (pin) viewModelScope.launch { refresh() }
    }
    fun setHiddenSession(id: String, hide: Boolean) { hiddenSessions.value = if (hide) hiddenSessions.value + id else hiddenSessions.value - id }
    fun setHiddenFolder(path: String, hide: Boolean) { hidden.value = if (hide) hidden.value + path else hidden.value - path }
    fun toggleCollapsed(key: String) { collapsed.value = if (key in collapsed.value) collapsed.value - key else collapsed.value + key }

    private fun visibleRefs(filter: (Session) -> Boolean): List<SessionRef> =
        (listing?.folders ?: emptyList()).filter { !isHidden(it) }.flatMap { f -> f.sessions.filter { !isHidden(it) && filter(it) }.map { SessionRef(it, f) } }

    val runningSessions: List<SessionRef>
        get() = visibleRefs { it.isRunning }.sortedWith(compareBy<SessionRef> { !it.session.isWaiting }.thenByDescending { it.session.lastActivityAt ?: Instant.EPOCH })
    val unreadSessions: List<SessionRef>
        get() = visibleRefs { isUnread(it) }.sortedByDescending { it.session.lastActivityAt ?: Instant.EPOCH }
    val pinnedSessions: List<SessionRef>
        get() {
            val byId = HashMap<String, SessionRef>()
            listing?.folders?.forEach { f -> f.sessions.forEach { if (it.id in pinned.value) byId[it.id] = SessionRef(it, f) } }
            return pinned.value.mapNotNull { byId[it] }
        }

    fun folders(search: String): List<Folder> {
        val l = listing ?: return emptyList()
        val q = search.trim().lowercase()
        val present = l.folders.map { it.path }.toSet()
        val all = l.folders + knownFolders.filter { it.key !in present }.map { Folder(it.key, it.value) }
        val result = all.mapNotNull { f ->
            if (isHidden(f) && !showHidden.value && q.isEmpty()) return@mapNotNull null
            val fm = f.name.lowercase().contains(q)
            val ss = f.sessions.filter { s ->
                (!unreadOnly.value || isUnread(s)) && (showMacOnly.value || s.remoteId != null || s.live) &&
                    (showHidden.value || !isHidden(s)) &&
                    (q.isEmpty() || fm || s.title.lowercase().contains(q) || (s.lastPrompt?.lowercase()?.contains(q) == true))
            }
            if (q.isNotEmpty() && ss.isEmpty() && !fm) return@mapNotNull null
            if (unreadOnly.value && ss.isEmpty()) return@mapNotNull null
            f.copy(sessions = ss)
        }
        return when (folderSort.value) {
            FolderSort.Alphabetical -> result.sortedBy { it.name.lowercase() }
            FolderSort.Recent -> result.sortedByDescending { it.lastActivity ?: Instant.EPOCH }
        }
    }
    fun flatSessions(search: String) = folders(search).flatMap { f -> f.sessions.map { SessionRef(it, f) } }.sortedByDescending { it.session.lastActivityAt ?: Instant.EPOCH }
}

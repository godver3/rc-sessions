package dev.rcsessions.app

import kotlinx.serialization.Serializable
import java.time.Instant

/** Parses the helper's ISO 8601 timestamps; null if missing or malformed. */
fun parseTime(s: String?): Instant? = try { s?.let { Instant.parse(it) } } catch (_: Exception) { null }

@Serializable
data class Listing(
    val host: String = "",
    val generatedAt: String? = null,
    val folders: List<Folder> = emptyList(),
    val system: SystemLoad? = null,
    val rev: String? = null,
    val delta: Boolean? = null,
    val removed: List<String>? = null,
) {
    /** Applies a delta response (only changed sessions) to this full listing. */
    fun merging(d: Listing): Listing {
        val drop = (d.removed ?: emptyList()).toMutableSet()
        d.folders.forEach { f -> f.sessions.forEach { drop += it.id } }
        val old = folders.associate { it.path to it.sessions }
        val merged = d.folders.map { f ->
            val sessions = ((old[f.path] ?: emptyList()).filter { it.id !in drop } + f.sessions)
                .sortedByDescending { it.lastActivityAt ?: Instant.EPOCH }
            f.copy(sessions = sessions)
        }
        return Listing(d.host, d.generatedAt, merged, d.system, d.rev)
    }
}

@Serializable
data class SystemLoad(
    val cpu: Int? = null,
    val load: List<Double> = emptyList(),
    val cores: Int = 0,
    val memUsedGB: Double = 0.0,
    val memTotalGB: Int = 0,
    val memPercent: Int = 0,
    val swapUsedGB: Double? = null,
    val claudeProcesses: Int = 0,
    val simulators: Int = 0,
)

@Serializable
data class Folder(
    val path: String,
    val name: String,
    val served: Boolean = false,
    val sessions: List<Session> = emptyList(),
) {
    val lastActivity: Instant? get() = sessions.mapNotNull { it.lastActivityAt }.maxOrNull()
}

@Serializable
data class Session(
    val id: String,
    val title: String = "",
    val lastPrompt: String? = null,
    val createdAt: String? = null,
    val lastActivity: String? = null,
    val remoteId: String? = null,
    val url: String? = null,
    val live: Boolean = false,
    val remoteLive: Boolean = false,
    val status: String? = null,
    val source: String? = null,
    val controllable: Boolean? = null,
) {
    val lastActivityAt: Instant? get() = parseTime(lastActivity)
    val isBusy get() = status == "busy" || status == "shell"
    val isWaiting get() = status == "waiting"
    val hasBackgroundTask get() = status == "background"
    val isRunning get() = isBusy || isWaiting || hasBackgroundTask
    val canType get() = controllable == true
    val heldOnMac get() = live && !remoteLive
}

@Serializable
data class ChatItem(
    val seq: Int,
    val role: String = "",
    val kind: String = "",
    val text: String = "",
    val name: String? = null,
    val error: Boolean? = null,
    val ts: String? = null,
    val src: String? = null,
    val poster: String? = null,
    val images: List<String>? = null,
    val queued: Boolean? = null,
)

@Serializable
data class TranscriptPage(
    val items: List<ChatItem> = emptyList(),
    val total: Int = 0,
    val pending: PendingPrompt? = null,
    val waiting: String? = null,
    val model: String? = null,
    val effort: String? = null,
    val screen: String? = null,
    val menu: TerminalMenu? = null,
    val form: TerminalForm? = null,
)

@Serializable
data class TerminalForm(val title: String = "", val description: String? = null, val rows: List<FormRow> = emptyList(), val hint: String? = null)

@Serializable
data class FormRow(val label: String, val value: String? = null, val cursor: Boolean = false) {
    val isToggle get() = value == "true" || value == "false"
}

@Serializable
data class TerminalMenu(
    val title: String? = null,
    val options: List<MenuOption> = emptyList(),
    val multi: Boolean = false,
    val hint: String? = null,
    val tabs: String? = null,
)

@Serializable
data class MenuOption(val n: Int, val label: String, val description: String? = null, val cursor: Boolean = false, val checked: Boolean? = null) {
    val takesText get() = Regex("^(Type something|Other|Something else|No, and tell Claude)").containsMatchIn(label)
}

@Serializable
data class PendingPrompt(
    val kind: String,
    val at: Double? = null,
    val questions: List<PendingQuestion>? = null,
    val tool: String? = null,
    val summary: String? = null,
    val canAlways: Boolean? = null,
)

@Serializable
data class PendingQuestion(val question: String = "", val header: String = "", val multiSelect: Boolean = false, val options: List<PendingOption> = emptyList())

@Serializable
data class PendingOption(val label: String, val description: String? = null, val preview: String? = null)

@Serializable
data class QuestionAnswer(val selected: List<Int> = emptyList(), val other: String = "")

@Serializable
data class ModelInfo(val id: String, val label: String, val blurb: String? = null)

@Serializable
data class ModelsResponse(
    val models: List<ModelInfo> = emptyList(),
    val macDefault: String? = null,
    val efforts: List<String>? = null,
    val macDefaultEffort: String? = null,
)

@Serializable
data class UsageReport(val fetchedAt: String? = null, val limits: List<UsageLimit> = emptyList())

@Serializable
data class UsageLimit(val label: String, val percent: Double = 0.0, val resets: String? = null, val resetsAt: String? = null, val windowHours: Double? = null)

@Serializable
data class StartResult(val remoteId: String? = null, val sessionId: String? = null, val url: String? = null)

@Serializable
data class Note(val id: String, val title: String = "", val body: String = "", val source: String? = null, val url: String? = null, val createdAt: String? = null)

@Serializable
data class DirSuggestion(val name: String, val path: String)

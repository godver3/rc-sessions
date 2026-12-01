package dev.rcsessions.app

import android.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.add
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.encodeToString
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder

class HelperError(message: String, val needsTrust: Boolean = false, val missing: Boolean = false) : Exception(message)

val json = Json { ignoreUnknownKeys = true; explicitNulls = false; coerceInputValues = true }

/** Talks to `helper/server.js` on the Mac. */
class HelperClient(val baseUrl: String, val token: String) {
    companion object {
        fun from(server: String, token: String): HelperClient? {
            var s = server.trim()
            if (s.isEmpty()) return null
            if (!s.contains("://")) s = "http://$s"
            return HelperClient(s.trimEnd('/'), token.trim())
        }
        private fun enc(s: String) = URLEncoder.encode(s, "UTF-8")
    }

    /** Absolute URL for a helper path such as `/api/file?path=…`. */
    fun urlFor(src: String): String = if (src.startsWith("http")) src else baseUrl + (if (src.startsWith("/")) src else "/$src")

    private suspend fun request(method: String, path: String, body: JsonElement? = null, timeoutSec: Int = 30): String =
        withContext(Dispatchers.IO) {
            val conn = URL(urlFor(path)).openConnection() as HttpURLConnection
            try {
                conn.requestMethod = method
                conn.connectTimeout = 10_000
                conn.readTimeout = timeoutSec * 1000
                conn.setRequestProperty("Authorization", "Bearer $token")
                if (body != null) {
                    conn.doOutput = true
                    conn.setRequestProperty("Content-Type", "application/json")
                    conn.outputStream.use { it.write(body.toString().toByteArray()) }
                }
                val code = conn.responseCode
                val text = (if (code in 200..299) conn.inputStream else conn.errorStream)?.bufferedReader()?.use { it.readText() } ?: ""
                if (code !in 200..299) {
                    val o = try { json.parseToJsonElement(text).jsonObject } catch (_: Exception) { null }
                    throw HelperError(
                        o?.get("error")?.jsonPrimitive?.contentOrNull ?: "The helper returned HTTP $code",
                        needsTrust = o?.get("needsTrust")?.jsonPrimitive?.booleanOrNull == true,
                        missing = o?.get("missing")?.jsonPrimitive?.booleanOrNull == true,
                    )
                }
                text
            } finally { conn.disconnect() }
        }

    private suspend inline fun <reified T> get(path: String, timeoutSec: Int = 30): T = json.decodeFromString(request("GET", path, null, timeoutSec))
    private suspend fun post(path: String, body: JsonObject, timeoutSec: Int = 90): JsonObject =
        json.parseToJsonElement(request("POST", path, body, timeoutSec).ifEmpty { "{}" }).jsonObject

    suspend fun listing(days: Int, include: List<String>, since: String?): Listing {
        var q = "api/sessions?days=$days"
        if (since != null) q += "&since=${enc(since)}"
        if (include.isNotEmpty()) q += "&include=${enc(include.joinToString(","))}"
        return get(q, 20)
    }

    suspend fun startSession(folder: String, name: String, prompt: String, permissionMode: String?, model: String?, effort: String?,
                             images: List<ByteArray>, trust: Boolean): StartResult {
        val body = buildJsonObject {
            put("folder", folder); put("name", name); put("prompt", prompt)
            permissionMode?.let { put("permissionMode", it) }
            model?.let { put("model", it) }
            effort?.let { put("effort", it) }
            putJsonArray("images") { images.forEach { add(Base64.encodeToString(it, Base64.NO_WRAP)) } }
            put("trust", trust)
        }
        return json.decodeFromJsonElement(StartResult.serializer(), post("api/sessions", body, 120))
    }

    suspend fun models(): ModelsResponse = get("api/models", 15)
    suspend fun usage(refresh: Boolean): UsageReport = get(if (refresh) "api/usage?refresh=1" else "api/usage", 60)
    suspend fun setModel(id: String, model: String) { post("api/sessions/$id/model", buildJsonObject { put("model", model) }, 30) }
    suspend fun setEffort(id: String, effort: String) { post("api/sessions/$id/effort", buildJsonObject { put("effort", effort) }, 30) }

    suspend fun pressForm(id: String, row: Int, key: String): TerminalForm? {
        val r = post("api/sessions/$id/form", buildJsonObject { put("row", row); put("key", key) }, 20)
        val f = r["form"] ?: return null
        return try { json.decodeFromJsonElement(TerminalForm.serializer(), f) } catch (_: Exception) { null }
    }

    suspend fun stopBackground(id: String): Int =
        post("api/sessions/$id/stop-background", buildJsonObject {}, 20)["stopped"]?.jsonPrimitive?.contentOrNull?.toIntOrNull() ?: 0

    suspend fun sendMessage(id: String, text: String, images: List<ByteArray>) {
        post("api/sessions/$id/input", buildJsonObject {
            put("text", text)
            putJsonArray("images") { images.forEach { add(Base64.encodeToString(it, Base64.NO_WRAP)) } }
        }, 90)
    }

    suspend fun sendKey(id: String, key: String) { post("api/sessions/$id/input", buildJsonObject { put("key", key) }, 30) }
    /** Types text without pressing Enter (used for "Other" answers in terminal menus). */
    suspend fun sendRaw(id: String, text: String) { post("api/sessions/$id/input", buildJsonObject { put("text", text); put("raw", "1") }, 30) }

    suspend fun resume(id: String): StartResult = json.decodeFromJsonElement(StartResult.serializer(), post("api/sessions/$id/resume", buildJsonObject {}))
    suspend fun takeOver(id: String): StartResult = json.decodeFromJsonElement(StartResult.serializer(), post("api/sessions/$id/takeover", buildJsonObject {}))
    suspend fun transcript(id: String, since: Int): TranscriptPage = get("api/sessions/$id/transcript?since=$since", 15)

    suspend fun answer(id: String, answers: List<QuestionAnswer>) {
        val body = buildJsonObject { put("answers", json.parseToJsonElement(json.encodeToString(answers))) }
        post("api/sessions/$id/answer", body, 60)
    }
    suspend fun answerPermission(id: String, decision: String) { post("api/sessions/$id/answer", buildJsonObject { put("decision", decision) }, 30) }

    suspend fun suggestDirs(path: String): List<DirSuggestion> {
        val r = json.parseToJsonElement(request("GET", "api/dirs?path=${enc(path)}", null, 10)).jsonObject
        return json.decodeFromJsonElement(kotlinx.serialization.builtins.ListSerializer(DirSuggestion.serializer()), r["dirs"] ?: return emptyList())
    }
    suspend fun addFolder(path: String, create: Boolean) { post("api/folders", buildJsonObject { put("path", path); put("create", create) }, 15) }

    suspend fun notificationsConfigured(): Boolean =
        json.parseToJsonElement(request("GET", "api/notifications", null, 15)).jsonObject["configured"]?.jsonPrimitive?.booleanOrNull == true

    /** Registers an FCM token (platform "android"). Returns whether the Mac can send pushes. */
    suspend fun registerDevice(token: String, finished: Boolean, waiting: Boolean): Boolean =
        post("api/devices", buildJsonObject {
            put("token", token); put("platform", "android"); put("finished", finished); put("waiting", waiting)
        }, 15)["configured"]?.jsonPrimitive?.booleanOrNull == true

    suspend fun testNotification(token: String) { post("api/notifications/test", buildJsonObject { put("token", token) }, 20) }

    suspend fun notes(): List<Note> {
        val r = json.parseToJsonElement(request("GET", "api/notes", null, 15)).jsonObject
        return json.decodeFromJsonElement(kotlinx.serialization.builtins.ListSerializer(Note.serializer()), r["notes"] ?: return emptyList())
    }
    suspend fun deleteNotes(id: String? = null) { request("DELETE", if (id != null) "api/notes/$id" else "api/notes", null, 15) }

    /** Raw bytes of a file the helper serves (images). */
    suspend fun bytes(src: String): ByteArray = withContext(Dispatchers.IO) {
        val conn = URL(urlFor(src)).openConnection() as HttpURLConnection
        try {
            conn.connectTimeout = 10_000; conn.readTimeout = 30_000
            conn.setRequestProperty("Authorization", "Bearer $token")
            if (conn.responseCode != 200) throw HelperError("Image not available")
            conn.inputStream.use { it.readBytes() }
        } finally { conn.disconnect() }
    }

    fun fileUrl(path: String) = "$baseUrl/api/file?path=${enc(path)}"
}

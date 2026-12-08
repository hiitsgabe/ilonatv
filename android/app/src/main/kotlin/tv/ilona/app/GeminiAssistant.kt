package tv.ilona.app

import android.util.Base64
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

/**
 * Sends the spoken clip to Gemini's Interactions API and gets a short spoken-style answer back. One plain HTTPS POST
 * with the WAV inline as base64; no SDK, no dependency. Runs on a background thread. generateContent is legacy and
 * the new flash models 503 or hang on it, so this uses /v1beta/interactions with the Api-Revision header.
 */
object GeminiAssistant {
    private const val URL = "https://generativelanguage.googleapis.com/v1beta/interactions"
    private const val API_REVISION = "2026-05-20"
    private val TTS_MODELS = listOf("gemini-3.8-flash-tts", "gemini-3.8-flash-lite-tts", "gemini-2.5-flash-preview-tts")

    /** Stand-ins for the chosen model, quickest first: Flash-Lite answers a short question as well, sooner. */
    private val STAND_INS = listOf("gemini-flash-lite-latest", "gemini-3.1-flash-lite", "gemini-flash-latest")
    private const val GEN = "https://generativelanguage.googleapis.com/v1beta/models"

    /** The answer spoken, as 24 kHz 16-bit mono PCM, or null. The Fire TV's own TTS is silent, so Gemini speaks.
     *  A deep "Charon" voice with an older, warm tone — the style line steers the delivery, it is not read aloud.
     *  The newer, quicker voice model first; the free tier's are often busy, so the next one stands in. */
    fun speech(key: String, text: String, pt: Boolean): ByteArray? {
        if (key.isBlank() || text.isBlank()) return null
        val styled = (if (pt) "Fale no tom caloroso e tranquilo de um senhor de idade: "
            else "Speak in the warm, easy tone of an older gentleman: ") + text
        val body = JSONObject()
            .put("contents", JSONArray().put(JSONObject().put(
                "parts", JSONArray().put(JSONObject().put("text", styled)))))
            .put("generationConfig", JSONObject()
                .put("responseModalities", JSONArray().put("AUDIO"))
                .put("speechConfig", JSONObject().put("voiceConfig", JSONObject()
                    .put("prebuiltVoiceConfig", JSONObject().put("voiceName", "Charon")))))
            .toString()
        for (model in TTS_MODELS) {
            if (busy(model) && model != TTS_MODELS.last()) continue
            val started = System.currentTimeMillis()
            val r = post("$GEN/$model:generateContent", key, body, readMs = 20000, revision = false)
            Log.i(TAG, "gemini tts $model ${r.code} in ${System.currentTimeMillis() - started} ms")
            if (r.ok) return runCatching { pcmOf(r.text) }.getOrNull()
            Log.w(TAG, "gemini tts $model: ${r.text.take(200)}")
            // A voice model that takes the request otherwise (a 400) may still be fine with the next one.
            if (r.code == 401 || r.code == 403) return null
            rest(model, r.code)
        }
        return null
    }

    private fun pcmOf(json: String): ByteArray {
        val data = JSONObject(json).getJSONArray("candidates").getJSONObject(0)
            .getJSONObject("content").getJSONArray("parts").getJSONObject(0)
            .getJSONObject("inlineData").getString("data")
        val bytes = Base64.decode(data, Base64.DEFAULT)
        // Raw PCM as a rule; a WAV is played from its data chunk.
        if (bytes.size < 44 || String(bytes, 0, 4) != "RIFF") return bytes
        var i = 12
        while (i + 8 <= bytes.size) {
            val size = (bytes[i + 4].toInt() and 0xff) or ((bytes[i + 5].toInt() and 0xff) shl 8) or
                ((bytes[i + 6].toInt() and 0xff) shl 16) or ((bytes[i + 7].toInt() and 0xff) shl 24)
            if (String(bytes, i, 4) == "data") return bytes.copyOfRange(i + 8, minOf(bytes.size, i + 8 + size))
            i += 8 + size
        }
        return bytes
    }

    private fun task(pt: Boolean, house: Boolean) = if (pt)
        "Você é o assistente de voz de uma TV (o launcher Ilona TV). O áudio é a fala do usuário. Use as funções " +
            "para o que elas fazem: procurar, abrir ou tocar filme, série, vídeo ou canal do YouTube; jogos de " +
            "esporte; timers e lembretes" + (if (house) "; a casa (luzes, tomadas, ar, cortinas, sensores...)" else "") +
            ". Para perguntas sobre o mundo de agora (notícias, resultados, preços, fatos recentes), pesquise no " +
            "Google. Para o resto, responda em português do Brasil, curto e natural, 1 a 3 frases, sem markdown: " +
            "a resposta é falada."
    else
        "You are the voice assistant of a TV (the Ilona TV launcher). The audio is the user speaking. Use the " +
            "functions for what they do: searching, opening or playing a movie, show, video or YouTube channel; " +
            "sports games; timers and reminders" + (if (house) "; the house (lights, plugs, AC, blinds, sensors...)"
            else "") + ". For questions about the world now (news, scores, prices, recent facts), search Google. " +
            "For anything else, answer in English, short and natural, 1 to 3 sentences, no markdown: the answer " +
            "is spoken."

    private fun fn(name: String, description: String, required: List<String>, vararg props: Pair<String, JSONObject>) =
        JSONObject().put("type", "function").put("name", name).put("description", description)
            .put("parameters", JSONObject().put("type", "object")
                .put("properties", JSONObject().apply { for ((k, v) in props) put(k, v) })
                .put("required", JSONArray(required)))

    private fun str(description: String, vararg choices: String) = JSONObject().put("type", "string")
        .put("description", description).apply { if (choices.isNotEmpty()) put("enum", JSONArray(choices.toList())) }

    private val SAY = "say" to str("One short natural line to speak, in the user's language, e.g. 'Here are some results for X'.")

    /** What the assistant can do on the TV: each call is the end of the turn, said with its own `say` line. */
    private fun tools(house: Boolean, search: Boolean) = JSONArray()
        .apply { if (search) put(JSONObject().put("type", "google_search")) }
        .put(fn("search_media", "Search, open or play a movie, show, video or YouTube channel.",
            listOf("query", "type"),
            "query" to str("Only the title or the channel name, without words like movie/show/video."),
            "type" to str("'youtube' if they say YouTube, video, or name a channel or youtuber (e.g. TED); 'movie' " +
                "for a film; 'series' for a show; else 'any'.", "movie", "series", "youtube", "any"),
            "what" to str("YouTube only: 'latest' to play a channel's newest video right away, 'history' if they ask " +
                "which video of a channel THEY watched last, else 'list'.", "latest", "history", "list"),
            SAY))
        .put(fn("sports_games", "Games and sports fixtures: 'does Barcelona play today?', 'what games are on?'. " +
            "The TV knows the schedule, you do not.", listOf("team"),
            "team" to str("The team as they said it, or '*' if none is named."),
            "when" to str("'next' for the NEXT game or the coming games, else 'today'.", "today", "next")))
        .put(fn("set_timer", "A countdown: 'timer for 10 minutes'.", listOf("seconds"),
            "seconds" to JSONObject().put("type", "integer").put("description", "How long, in seconds."),
            "label" to str("What it is for, if they said, in their language; else empty."),
            SAY))
        .put(fn("set_reminder", "A reminder at a time: 'remind me at 8 pm about the game'. Use the current time " +
            "given below for today's date.", listOf("at", "label"),
            "at" to str("Local date and time, YYYY-MM-DDTHH:MM."),
            "label" to str("What to remind, in their language."),
            SAY))
        .put(fn("cancel_timers", "Cancel every timer and reminder.", emptyList(), SAY))
        .apply {
            if (house) put(fn("home_assistant", "Control or ask about the house: lights, plugs, climate, blinds, " +
                "locks, sensors, scenes.", listOf("command"),
                "command" to str("The request as the user said it, in their language, e.g. 'apaga a luz da sala'.")))
        }

    /**
     * What the Companion needs to ask Gemini as the TV would, with the phone's mic: the key, the prompt, the tools,
     * and the models in order with their thinking level. The answer comes back to [Assistant.remote].
     */
    fun recipe(key: String, model: String, pt: Boolean, grounding: String, house: Boolean, color: Int): String = JSONObject()
        .put("key", key)
        .put("color", color)
        .put("revision", API_REVISION)
        .put("prompt", if (grounding.isBlank()) task(pt, house) else task(pt, house) + "\n\n" + grounding)
        .put("tools", tools(house, search = true))
        .put("models", JSONArray().apply {
            for (m in (listOf(model) + STAND_INS).distinct()) {
                put(JSONObject().put("id", m).apply { thinking(m)?.let { put("thinking", it) } })
            }
        })
        .toString()

    /** Gemini's turn: an answer to show and speak, or one of [tools]' calls with its arguments. */
    class Answer(val text: String, val call: String? = null, val args: JSONObject = JSONObject())

    /**
     * The answer, or an error text starting with '⚠'. [model] e.g. "gemini-3.6-flash". [grounding] is the live facts
     * Gemini cannot know on its own (the time, the weather). [house]: Home Assistant is set up.
     */
    fun ask(key: String, model: String, wav: ByteArray, pt: Boolean, grounding: String = "", house: Boolean = false): Answer {
        if (key.isBlank()) return Answer("⚠ no key")
        val prompt = if (grounding.isBlank()) task(pt, house) else task(pt, house) + "\n\n" + grounding
        val audio = Base64.encodeToString(wav, Base64.NO_WRAP)
        var last = "⚠ busy"
        val models = (listOf(model) + STAND_INS).distinct()
        for ((n, m) in models.withIndex()) {
            // A model that was just busy is skipped for a while; the last one is still tried.
            if (busy(m) && n < models.lastIndex) continue
            val started = System.currentTimeMillis()
            // What a model will not take goes, a piece at a time, and stays off for it: the thinking level, then
            // Google Search beside the functions (a model without the combination).
            var trim = trimmed[m] ?: 0
            var r: Reply
            while (true) {
                val body = JSONObject()
                    .put("model", m)
                    .put("input", JSONArray()
                        .put(JSONObject().put("type", "text").put("text", prompt))
                        .put(JSONObject().put("type", "audio").put("data", audio).put("mime_type", "audio/wav")))
                    .put("tools", tools(house, search = trim < 2))
                if (trim == 0) thinking(m)?.let { body.put("generation_config", JSONObject().put("thinking_level", it)) }
                r = post(URL, key, body.toString(), readMs = 15000, revision = true)
                if (r.code != 400 || trim == 2) break
                Log.w(TAG, "gemini $m 400 at trim $trim: ${r.text.take(200)}")
                trim++
            }
            if (r.ok) trimmed[m] = trim
            Log.i(TAG, "gemini $m ${r.code} in ${System.currentTimeMillis() - started} ms")
            if (r.ok) return answerOf(r.text) ?: Answer("⚠ no answer")
            last = "⚠ ${firstError(r.text) ?: if (r.code == 0) r.text else "HTTP ${r.code}"}"
            if (!r.standIn) return Answer(last)
            rest(m, r.code)
        }
        return Answer(last)
    }

    // A one-line intent or a few sentences need no long thought; it is most of the wait. 3.8 has no "minimal".
    private fun thinking(model: String): String? = when {
        model == "gemini-flash-latest" || model.startsWith("gemini-3.8") -> "low"
        model.startsWith("gemini-3") || model.startsWith("gemini-flash-lite") -> "minimal"
        else -> null
    }

    private class Reply(val code: Int, val text: String) {
        val ok get() = code in 200..299
        // Busy, over the free tier's limit, down, slow or unknown: another model may answer. A bad key or a bad
        // request would fail on every one.
        val standIn get() = code == 0 || code == 404 || code == 408 || code == 429 || code >= 500
    }

    private fun post(url: String, key: String, body: String, readMs: Int, revision: Boolean): Reply = try {
        val conn = (URL(url).openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            doOutput = true
            connectTimeout = 8000
            readTimeout = readMs
            setRequestProperty("Content-Type", "application/json")
            setRequestProperty("x-goog-api-key", key)
            if (revision) setRequestProperty("Api-Revision", API_REVISION)
        }
        conn.outputStream.use { it.write(body.toByteArray()) }
        val code = conn.responseCode
        Reply(code, ((if (code in 200..299) conn.inputStream else conn.errorStream)?.bufferedReader()?.use { it.readText() }).orEmpty())
    } catch (e: Throwable) {
        Log.w(TAG, "gemini call failed: ${e.message}")
        Reply(0, e.message ?: "network")
    }

    private val restUntil = java.util.concurrent.ConcurrentHashMap<String, Long>()
    private val trimmed = java.util.concurrent.ConcurrentHashMap<String, Int>()

    private fun busy(model: String) = (restUntil[model] ?: 0L) > System.currentTimeMillis()

    // A model that does not exist for this key, or takes the request otherwise, stays aside for the day; a busy
    // one for a few minutes.
    private fun rest(model: String, code: Int) {
        restUntil[model] = System.currentTimeMillis() + if (code == 400 || code == 404) 86_400_000L else 180_000L
    }

    /** The first function call in an Interactions response, else the text of its model_output step(s); the
     *  search steps before a grounded answer are skipped. */
    private fun answerOf(json: String): Answer? = runCatching {
        val steps = JSONObject(json).getJSONArray("steps")
        val out = StringBuilder()
        for (i in 0 until steps.length()) {
            val step = steps.getJSONObject(i)
            when (step.optString("type")) {
                "function_call" -> return Answer("", step.optString("name"), argsOf(step.opt("arguments")))
                "model_output" -> {
                    val content = step.optJSONArray("content") ?: continue
                    for (j in 0 until content.length()) {
                        val part = content.getJSONObject(j)
                        if (part.optString("type") == "text") out.append(part.optString("text"))
                    }
                }
            }
        }
        out.toString().trim().ifEmpty { null }?.let { Answer(it) }
    }.getOrNull()

    // An object, as documented; a JSON string, as other Gemini APIs give them, is read too.
    private fun argsOf(a: Any?): JSONObject = when (a) {
        is JSONObject -> a
        is String -> runCatching { JSONObject(a) }.getOrDefault(JSONObject())
        else -> JSONObject()
    }

    private fun firstError(json: String): String? = runCatching {
        JSONObject(json).getJSONObject("error").getString("message").take(120)
    }.getOrNull()
}

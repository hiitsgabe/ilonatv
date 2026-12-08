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

    private fun task(pt: Boolean) = (if (pt)
        "Você é o assistente de voz de uma TV (o launcher Ilona TV). O áudio é a fala do usuário. Se a pessoa pedir para " +
            "procurar, achar, abrir ou TOCAR um filme, série, vídeo ou canal do YouTube, responda APENAS com um JSON " +
            "numa linha, nada mais: {\"search\":\"<só o título ou o nome do canal, sem as palavras filme/série/vídeo>\"," +
            "\"type\":\"<movie|series|youtube|any>\",\"what\":\"<latest|history|list>\",\"say\":\"<uma frase curta e " +
            "natural, tipo 'Achei alguns resultados para X'>\"}. Use 'youtube' se ela disser YouTube, vídeo ou o nome " +
            "de um canal ou youtuber (ex.: TED, National Geographic), 'movie' para filme, 'series' para série, senão " +
            "'any'. 'what' só importa no YouTube: 'latest' se ela pedir para abrir/tocar o último ou mais novo vídeo " +
            "de um canal (toca direto), 'history' se perguntar qual foi o último vídeo que ELA assistiu de um canal, " +
            "senão 'list' (mostra os vídeos). Se ela perguntar de JOGOS de futebol ou esporte (ex.: 'hoje tem jogo " +
            "do Barcelona?', 'quais os jogos de hoje?', 'os Lakers jogam hoje?'), responda com o mesmo JSON com " +
            "\"type\":\"games\" e \"search\" = o nome do time como ela disse (Barcelona, Lakers...), ou \"*\" se " +
            "não citar time; \"what\" = 'next' se ela perguntar pelo PRÓXIMO jogo ou pelos próximos jogos, senão " +
            "'today'; a TV sabe a tabela, você não, então deixe \"say\" vazio. Para qualquer outra coisa, responda em " +
            "português, curto e natural, 1 a 3 frases."
    else
        "You are the voice assistant of a TV (the Ilona TV launcher). The audio is the user speaking. If they ask to " +
            "search, find, open or PLAY a movie, show, video or YouTube channel, reply with ONLY a one-line JSON and " +
            "nothing else: {\"search\":\"<the title or channel name only, no words like movie/show/video>\"," +
            "\"type\":\"<movie|series|youtube|any>\",\"what\":\"<latest|history|list>\",\"say\":\"<one short natural " +
            "line, like 'Here are some results for X'>\"}. Use 'youtube' if they say YouTube, video, or name a channel " +
            "or youtuber (e.g. TED, National Geographic), 'movie' for a film, 'series' for a show, else 'any'. 'what' " +
            "matters only for YouTube: 'latest' if they ask to open/play a channel's latest or newest video (it plays " +
            "right away), 'history' if they ask which video of a channel THEY watched last, else 'list' (shows the " +
            "videos). If they ask about GAMES or sports fixtures (e.g. 'does Barcelona play today?', 'what games are on " +
            "today?', 'do the Lakers play tonight?'), reply with the same JSON with \"type\":\"games\" and \"search\" " +
            "= the team as they said it (Barcelona, Lakers...), or \"*\" if no team is named; \"what\" = 'next' " +
            "if they ask for the NEXT game or the coming games, else 'today'; the TV knows the schedule and you do " +
            "not, so leave \"say\" empty. For anything else, answer in English, short and natural, 1 to 3 sentences.")

    /**
     * The answer text, or a short error string starting with '⚠'. [model] e.g. "gemini-3.6-flash". [grounding] is the
     * live facts Gemini cannot know on its own (the time, the weather), injected so it can answer them.
     */
    fun ask(key: String, model: String, wav: ByteArray, pt: Boolean, grounding: String = ""): String {
        if (key.isBlank()) return "⚠ no key"
        val prompt = if (grounding.isBlank()) task(pt) else task(pt) + "\n\n" + grounding
        val audio = Base64.encodeToString(wav, Base64.NO_WRAP)
        var last = "⚠ busy"
        val models = (listOf(model) + STAND_INS).distinct()
        for ((n, m) in models.withIndex()) {
            // A model that was just busy is skipped for a while; the last one is still tried.
            if (busy(m) && n < models.lastIndex) continue
            val body = JSONObject()
                .put("model", m)
                .put("input", JSONArray()
                    .put(JSONObject().put("type", "text").put("text", prompt))
                    .put(JSONObject().put("type", "audio").put("data", audio).put("mime_type", "audio/wav")))
            thinking(m)?.let { body.put("generation_config", JSONObject().put("thinking_level", it)) }
            val started = System.currentTimeMillis()
            var r = post(URL, key, body.toString(), readMs = 15000, revision = true)
            // A model that will not take the thinking level still answers without it.
            if (r.code == 400 && body.has("generation_config")) {
                Log.w(TAG, "gemini $m: ${r.text.take(200)}")
                body.remove("generation_config")
                r = post(URL, key, body.toString(), readMs = 15000, revision = true)
            }
            Log.i(TAG, "gemini $m ${r.code} in ${System.currentTimeMillis() - started} ms")
            if (r.ok) return answerOf(r.text) ?: "⚠ no answer"
            last = "⚠ ${firstError(r.text) ?: if (r.code == 0) r.text else "HTTP ${r.code}"}"
            if (!r.standIn) return last
            rest(m, r.code)
        }
        return last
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

    private fun busy(model: String) = (restUntil[model] ?: 0L) > System.currentTimeMillis()

    // A model that does not exist for this key, or takes the request otherwise, stays aside for the day; a busy
    // one for a few minutes.
    private fun rest(model: String, code: Int) {
        restUntil[model] = System.currentTimeMillis() + if (code == 400 || code == 404) 86_400_000L else 180_000L
    }

    /** The text of the model_output step(s) in an Interactions response. */
    private fun answerOf(json: String): String? = runCatching {
        val steps = JSONObject(json).getJSONArray("steps")
        val out = StringBuilder()
        for (i in 0 until steps.length()) {
            val step = steps.getJSONObject(i)
            if (step.optString("type") != "model_output") continue
            val content = step.optJSONArray("content") ?: continue
            for (j in 0 until content.length()) {
                val part = content.getJSONObject(j)
                if (part.optString("type") == "text") out.append(part.optString("text"))
            }
        }
        out.toString().trim().ifEmpty { null }
    }.getOrNull()

    private fun firstError(json: String): String? = runCatching {
        JSONObject(json).getJSONObject("error").getString("message").take(120)
    }.getOrNull()
}

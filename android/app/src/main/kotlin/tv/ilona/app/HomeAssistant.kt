package tv.ilona.app

import android.util.Log
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

/**
 * The house through Home Assistant's own conversation agent: the sentence goes as the person said it, and HA answers
 * in words (done, the state asked for, or why not). Its built-in agent, or the LLM agent set up in HA. Blocking.
 */
object HomeAssistant {
    /** HA's spoken answer, or a line starting with '⚠' when it could not be asked. */
    fun ask(url: String, token: String, text: String, pt: Boolean): String = try {
        val body = JSONObject().put("text", text).put("language", if (pt) "pt-BR" else "en").toString()
        val conn = (URL("$url/api/conversation/process").openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            doOutput = true
            connectTimeout = 5000
            readTimeout = 15000
            setRequestProperty("Content-Type", "application/json")
            setRequestProperty("Authorization", "Bearer $token")
        }
        conn.outputStream.use { it.write(body.toByteArray()) }
        val code = conn.responseCode
        if (code !in 200..299) {
            Log.w(TAG, "home assistant $code")
            if (code == 401) (if (pt) "⚠ O Home Assistant recusou o token." else "⚠ Home Assistant refused the token.")
            else "⚠ Home Assistant: HTTP $code"
        } else {
            val json = JSONObject(conn.inputStream.bufferedReader().use { it.readText() })
            speechOf(json) ?: if (pt) "Feito." else "Done."
        }
    } catch (e: Throwable) {
        Log.w(TAG, "home assistant failed: ${e.message}")
        if (pt) "⚠ Não consegui falar com o Home Assistant." else "⚠ I couldn't reach Home Assistant."
    }

    fun speechOf(json: JSONObject): String? =
        json.optJSONObject("response")?.optJSONObject("speech")?.optJSONObject("plain")
            ?.optString("speech")?.trim()?.ifEmpty { null }
}

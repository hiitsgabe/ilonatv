package tv.ilona.app

import android.os.SystemClock
import android.view.InputDevice
import android.view.InputEvent
import android.view.KeyCharacterMap
import android.view.KeyEvent

/**
 * The phone's keys while another app is in front, run by the Companion over ADB as the shell user:
 * `CLASSPATH=<this APK> app_process / tv.ilona.app.KeyServer`. `input keyevent` starts a new runtime
 * per press, most of a second on a Fire TV; this one starts once and injects each key in milliseconds.
 *
 * It reads the lines a shell would run, `input keyevent 24 24 >/dev/null 2>&1; echo k`, and answers `k`
 * once their keys went in, so the Companion talks to it and to a plain shell alike.
 */
object KeyServer {
    // InputManager.INJECT_INPUT_EVENT_MODE_WAIT_FOR_FINISH, as `input` injects.
    private const val WAIT_FOR_FINISH = 2

    @JvmStatic
    fun main(args: Array<String>) {
        // InputManagerGlobal from Android 14; InputManager.getInstance() before.
        val im = runCatching {
            Class.forName("android.hardware.input.InputManagerGlobal").getMethod("getInstance").invoke(null)
        }.getOrNull() ?: Class.forName("android.hardware.input.InputManager").getMethod("getInstance").invoke(null)
        val inject = im.javaClass.getMethod("injectInputEvent", InputEvent::class.java, Int::class.javaPrimitiveType)
        val input = System.`in`.bufferedReader()
        while (true) {
            val line = input.readLine() ?: return
            for (code in codes(line)) {
                val at = SystemClock.uptimeMillis()
                for (action in intArrayOf(KeyEvent.ACTION_DOWN, KeyEvent.ACTION_UP)) {
                    val e = KeyEvent(
                        at, at, action, code, 0, 0, KeyCharacterMap.VIRTUAL_KEYBOARD, 0, 0, InputDevice.SOURCE_KEYBOARD,
                    )
                    inject.invoke(im, e, WAIT_FOR_FINISH)
                }
            }
            println("k")
        }
    }

    /** The keycodes after `keyevent`, up to the first word that is not one. */
    fun codes(line: String): List<Int> =
        line.trim().split(Regex("\\s+")).dropWhile { it != "keyevent" }.drop(1)
            .takeWhile { it.toIntOrNull() != null }.map { it.toInt() }.filter { it in 0..999 }
}

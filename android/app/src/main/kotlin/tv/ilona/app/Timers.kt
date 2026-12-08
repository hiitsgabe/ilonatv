package tv.ilona.app

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log

/**
 * The assistant's timers and reminders. Fire TV has no clock app (AlarmClock's intents find nothing), so they are
 * AlarmManager alarms of our own: kept in prefs, put back at boot, and announced by [TimerReceiver] with a chime and
 * Gemini's voice over whatever is on screen. A TV that is off says nothing; they are reminders, not wake-up alarms.
 */
object Timers {
    private const val PREFS = "ilona_timers"

    fun add(ctx: Context, at: Long, label: String) {
        val id = (System.currentTimeMillis() and 0x7fffffff).toInt()
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString("$id", "$at|$label").apply()
        schedule(ctx, id, at, label)
    }

    /** How many were set. */
    fun cancelAll(ctx: Context): Int {
        val prefs = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val all = prefs.all.keys.mapNotNull { it.toIntOrNull() }
        val am = ctx.getSystemService(AlarmManager::class.java)
        for (id in all) am.cancel(intent(ctx, id, ""))
        prefs.edit().clear().apply()
        return all.size
    }

    /** At boot: AlarmManager forgets its alarms. Those whose time went by while the TV was off are dropped. */
    fun restore(ctx: Context) {
        val prefs = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val now = System.currentTimeMillis()
        for ((key, value) in prefs.all) {
            val id = key.toIntOrNull()
            val (at, label) = (value as? String)?.split('|', limit = 2)?.takeIf { it.size == 2 } ?: listOf("0", "")
            val time = at.toLongOrNull() ?: 0L
            if (id == null || time <= now) prefs.edit().remove(key).apply()
            else schedule(ctx, id, time, label)
        }
    }

    fun fired(ctx: Context, id: Int) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().remove("$id").apply()
    }

    private fun schedule(ctx: Context, id: Int, at: Long, label: String) {
        val am = ctx.getSystemService(AlarmManager::class.java)
        val pi = intent(ctx, id, label)
        // Android 12+ may refuse exact alarms; a few minutes late beats none.
        if (Build.VERSION.SDK_INT >= 31 && !am.canScheduleExactAlarms()) {
            am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, pi)
        } else {
            am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, at, pi)
        }
        Log.i(TAG, "timer $id at $at: $label")
    }

    private fun intent(ctx: Context, id: Int, label: String) = PendingIntent.getBroadcast(
        ctx, id,
        Intent(ctx, TimerReceiver::class.java).putExtra("id", id).putExtra("label", label),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )
}

class TimerReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getIntExtra("id", 0)
        Timers.fired(context, id)
        val pt = context.language() == "pt"
        val label = intent.getStringExtra("label").orEmpty().trim()
        val line = when {
            label.isEmpty() -> if (pt) "O seu timer acabou." else "Your timer is done."
            else -> if (pt) "Lembrete: $label" else "Reminder: $label"
        }
        // The overlay is the accessibility service's; without it there is nowhere to show the line.
        val service = HomeWatcher.instance
            ?: run { Log.w(TAG, "timer $id: no assistant service to announce it"); return }
        Assistant.announce(service, context.assistantColor(), line)
    }
}

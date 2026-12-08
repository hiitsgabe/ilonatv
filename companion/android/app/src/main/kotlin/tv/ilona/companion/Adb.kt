package tv.ilona.companion

import android.os.Handler
import android.os.Looper
import dadb.AdbKeyPair
import dadb.AdbShellPacket
import dadb.AdbShellStream
import dadb.Dadb
import dadb.SyncResult
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.CancellationException
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

private class Unreachable(cause: Throwable) : IOException(cause)

// Ilona TV's own key injector, run from its installed APK (tv.ilona.app.KeyServer); companion/lib/desktop/adb.dart
// runs the same.
private const val KEY_SERVER =
    "p=\$(pm path tv.ilona.app | head -n 1); CLASSPATH=\${p#package:} exec app_process / tv.ilona.app.KeyServer"

/** ADB to the TV with dadb, all of it off the main thread; answers go back on the main thread. State is main-thread only. */
class Adb(private val dir: File) {
    private val pool = Executors.newCachedThreadPool()
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var dadb: Dadb? = null
    private var pending: Future<Dadb>? = null
    private var pendingAt = ""
    @Volatile private var keys: AdbShellStream? = null
    @Volatile private var keysServer = false
    @Volatile private var keysAnswered = false
    @Volatile private var plainKeys = false
    // Not the instance's monitor: keyPair() holds that, and a key write can block on the socket.
    private val keyLock = Any()

    fun onCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "connect" -> connect(call.argument<String>("host")!!, call.argument<Int>("port")!!, result)
            "shell" -> off(result) {
                val r = live().shell(call.argument<String>("cmd")!!)
                mapOf("exitCode" to r.exitCode, "output" to r.allOutput)
            }
            "keys" -> off(result) {
                keys(call.argument<List<Int>>("codes")!!)
                null
            }
            "install" -> off(result) { install(File(call.argument<String>("path")!!)) }
            "close" -> { close(); result.success(null) }
            else -> result.notImplemented()
        }
    }

    fun close() {
        drop(pending)
        pending = null
        release(dadb)
        dadb = null
    }

    // Closing waits on the socket, so never on the main thread.
    private fun release(d: Dadb?) {
        val k = keys
        keys = null
        pool.execute {
            runCatching { k?.close() }
            runCatching { d?.close() }
        }
    }

    // An attempt the TV accepted after its 60 s were up holds an open connection nobody adopted.
    private fun drop(p: Future<Dadb>?) {
        if (p != null && !p.cancel(true)) runCatching { p.get() }.getOrNull()?.takeIf { it !== dadb }?.close()
    }

    private fun connect(host: String, port: Int, result: MethodChannel.Result) {
        val at = "$host:$port"
        // A Retry while the TV still shows the prompt keeps waiting on the same connection, so no second prompt.
        val attempt = pending?.takeIf { pendingAt == at && (!it.isDone || runCatching { it.get() }.isSuccess) }
            ?: pool.submit<Dadb> { open(host, port) }.also { drop(pending); pending = it; pendingAt = at }
        pool.execute {
            val answer: Any = try {
                attempt.get(60, TimeUnit.SECONDS)
            } catch (e: TimeoutException) {
                "unauthorized"
            } catch (e: CancellationException) {
                "unauthorized"
            } catch (e: ExecutionException) {
                if (e.cause is Unreachable) "unreachable" else "unauthorized"
            }
            main.post {
                if (answer is Dadb) {
                    if (pending === attempt) pending = null
                    if (dadb !== answer) {
                        release(dadb)
                        plainKeys = false
                    }
                    dadb = answer
                    // Started now, so the first press does not wait for it.
                    pool.execute { runCatching { synchronized(keyLock) { keyShell() } } }
                    result.success("ok")
                } else {
                    result.success(answer)
                }
            }
        }
    }

    private fun open(host: String, port: Int): Dadb {
        // Checked apart so a TV with network debugging off (refused, no route) is told from a prompt not accepted.
        try {
            Socket().use { it.connect(InetSocketAddress(host, port), 5000) }
        } catch (e: IOException) {
            throw Unreachable(e)
        }
        val d = Dadb.create(host, port, keyPair(), connectTimeout = 5000)
        try {
            // Blocks in the handshake until the TV's "Allow debugging?" is answered.
            d.shell("echo ok")
        } catch (e: Throwable) {
            d.close()
            throw e
        }
        if (Thread.interrupted()) {
            d.close()
            throw CancellationException()
        }
        return d
    }

    // In filesDir so the TV's "Always allow" keeps matching this phone across launches.
    @Synchronized
    private fun keyPair(): AdbKeyPair {
        val private = File(dir, "adbkey")
        val public = File(dir, "adbkey.pub")
        if (private.exists() && public.exists()) runCatching { return AdbKeyPair.read(private, public) }
        AdbKeyPair.generate(private, public)
        return AdbKeyPair.read(private, public)
    }

    // One stream for every key: no stream to open per press. A press returns once the TV ran it, so presses made
    // meanwhile go together. The stream is Ilona TV's KeyServer, which injects in milliseconds; `input` starts a
    // runtime per line, most of a second on a TV, so it is only for a TV whose Ilona TV has none.
    // A stream that died (the TV's adbd restarted it) gets one fresh one before the keys fail.
    private fun keys(codes: List<Int>) {
        val cmd = "input keyevent ${codes.joinToString(" ")} >/dev/null 2>&1; echo k\n"
        synchronized(keyLock) {
            repeat(2) {
                val shell = try {
                    keyShell().also { it.write(cmd) }
                } catch (e: Exception) {
                    ended(keys)
                    keyShell().also { it.write(cmd) }
                }
                val done = pool.submit {
                    while (true) {
                        when (val p = shell.read()) {
                            is AdbShellPacket.StdOut -> if (p.payload.contains('k'.code.toByte())) break
                            is AdbShellPacket.Exit -> throw Ended()
                            else -> {}
                        }
                    }
                }
                try {
                    done.get(5, TimeUnit.SECONDS)
                    keysAnswered = true
                    return
                } catch (e: ExecutionException) {
                    if (!(e.cause is Ended && ended(shell))) {
                        dropKeys(shell)
                        throw e
                    }
                } catch (e: Exception) {
                    done.cancel(true)
                    dropKeys(shell)
                    throw e
                }
            }
            throw Ended()
        }
    }

    private class Ended : IOException("shell ended")

    private fun keyShell() = keys ?: live().openShell(if (plainKeys) "sh" else KEY_SERVER).also {
        keys = it
        keysServer = !plainKeys
        keysAnswered = false
    }

    // A KeyServer that ended before it ever answered did not start: an Ilona TV without one, or an Android it does
    // not run on. The plain shell from then on; true when that is new, and the keys can go again.
    private fun ended(shell: AdbShellStream?): Boolean {
        val fallBack = shell != null && keys === shell && keysServer && !keysAnswered
        if (fallBack) plainKeys = true
        dropKeys(shell)
        return fallBack
    }

    private fun dropKeys(shell: AdbShellStream?) {
        if (keys === shell) keys = null
        runCatching { shell?.close() }
    }

    // Push, then pm install: dadb's streamed `cmd package install` never returns on Fire OS 7 (AFTTI43).
    private fun install(apk: File): Any {
        val d = live()
        val remote = "/data/local/tmp/ilonatv.apk"
        val pushed = d.push(apk, remote)
        if (pushed is SyncResult.Failure) return mapOf("error" to "push failed: ${pushed.reason}")
        val out = d.shell("pm install -r $remote; rm -f $remote").allOutput.trim()
        return if (out.startsWith("Success")) "ok" else mapOf("error" to out)
    }

    private fun live() = dadb ?: throw IOException("not connected")

    private fun off(result: MethodChannel.Result, work: () -> Any?) {
        pool.execute {
            val r = runCatching(work)
            main.post { r.fold({ result.success(it) }, { result.error("adb", it.message ?: it.toString(), null) }) }
        }
    }
}

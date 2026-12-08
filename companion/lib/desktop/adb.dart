import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../adb.dart';
import 'platform_tools.dart';

/// `adb devices`: serial to state (device, unauthorized, offline).
Map<String, String> parseDevices(String out) => {
  for (final m in RegExp(r'^(\S+)\t(\S+)\s*$', multiLine: true).allMatches(out))
    m.group(1)!: m.group(2)!,
};

/// Whether `adb connect` reached nothing; "failed to authenticate" is the
/// TV's prompt still up, which adb keeps waiting on.
bool connectFailed(String out) => RegExp(
  r'^(failed to connect|cannot connect|unable to connect)',
  multiLine: true,
).hasMatch(out);

/// Null when `adb pair` paired, else adb's reason.
String? pairFailure(String out) {
  if (out.contains('Successfully paired')) return null;
  final why = out.trim();
  return why.isEmpty ? 'pairing failed' : why;
}

// adb's own errors, not the TV's command: the device is gone.
final _lost = RegExp(
  r"^(?:adb|error): (?:device '.*' not found|device offline|device unauthorized|no devices|closed|protocol fault)",
  multiLine: true,
);

/// ADB to the TV with the adb binary from [PlatformTools], every command an
/// argument list (never a shell string), every call bounded. The same
/// contract as Adb.kt on Android: one connection, one shell kept open for
/// keys, all of it dropped on [close].
class DesktopAdb implements AdbBackend {
  DesktopAdb({
    PlatformTools? tools,
    Future<bool> Function(String host, int port)? reachable,
    this.poll = const Duration(seconds: 1),
    this.authWait = const Duration(seconds: 60),
    this.shellTimeout = const Duration(seconds: 30),
  }) : tools = tools ?? PlatformTools(),
       _reachable = reachable ?? _tcpOpen;

  final PlatformTools tools;
  final Future<bool> Function(String host, int port) _reachable;
  final Duration poll;

  /// How long the TV's "Allow debugging?" may stay unanswered, as Adb.kt.
  final Duration authWait;
  final Duration shellTimeout;

  String? _serial;
  Process? _keys;
  Completer<void>? _ran;
  bool _keysServer = false;
  bool _keysAnswered = false;
  bool _plainKeys = false;
  int _gen = 0;
  final _running = <Process>{};

  @override
  bool get ready => tools.adbPath() != null;

  @override
  Future<void> download({void Function(int got, int total)? progress}) =>
      tools.download(progress: progress);

  @override
  Future<bool> canPair() async => await tools.pairAdbPath() != null;

  Future<ShellResult> _run(
    List<String> args, {
    Duration? timeout,
    String? adb,
  }) async {
    final exe = adb ?? tools.adbPath();
    if (exe == null) return const ShellResult(-1, 'no adb');
    final g = _gen;
    final Process p;
    try {
      p = await tools.start(exe, args);
    } on ProcessException catch (e) {
      return ShellResult(-1, e.message);
    }
    _running.add(p);
    final out = BytesBuilder(copy: false);
    final subs = [p.stdout.listen(out.add), p.stderr.listen(out.add)];
    final drained = Future.wait(subs.map((s) => s.asFuture<void>()));
    var code = await p.exitCode.timeout(
      timeout ?? shellTimeout,
      onTimeout: () {
        p.kill();
        return -1;
      },
    );
    // The adb server the first command forks can hold the pipes open: exit, not the streams' end, is done.
    await drained.timeout(
      const Duration(milliseconds: 500),
      onTimeout: () => const [],
    );
    for (final s in subs) {
      s.cancel();
    }
    _running.remove(p);
    // Killed by close: like a dropped connection, not the TV's answer.
    if (g != _gen) code = -1;
    final text = utf8.decode(out.takeBytes(), allowMalformed: true);
    if (code != 0 && _lost.hasMatch(text)) code = -1;
    return ShellResult(code, text);
  }

  @override
  Future<AdbResult> connect(String host, int port) async {
    final g = _gen;
    if (!ready || !await _reachable(host, port)) return AdbResult.unreachable;
    final serial = '$host:$port';
    final r = await _run([
      'connect',
      serial,
    ], timeout: const Duration(seconds: 15));
    if (r.exitCode == -1 || connectFailed(r.output)) {
      return AdbResult.unreachable;
    }
    final until = DateTime.now().add(authWait);
    while (g == _gen) {
      final d = await _run(['devices']);
      if (parseDevices(d.output)[serial] == 'device') {
        if (g != _gen) break;
        if (_serial != serial) {
          _keys?.kill();
          _keys = null;
          _plainKeys = false;
        }
        _serial = serial;
        return AdbResult.ok;
      }
      if (DateTime.now().isAfter(until)) break;
      await Future<void>.delayed(poll);
    }
    return AdbResult.unauthorized;
  }

  @override
  Future<String?> pair(String host, int port, String code) async {
    if (!RegExp(r'^\d{6}$').hasMatch(code)) return 'bad code';
    final adb = await tools.pairAdbPath();
    if (adb == null) return 'adb is older than platform-tools 30';
    final r = await _run(['pair', '$host:$port', code], adb: adb);
    return pairFailure(r.output);
  }

  @override
  Future<ShellResult> shell(String cmd) async {
    final s = _serial;
    if (s == null) return const ShellResult(-1, 'not connected');
    return _run(['-s', s, 'shell', cmd]);
  }

  // Android's keycodes are well under 1000; anything else is not a key.
  @override
  Future<bool> keys(List<int> codes) async {
    if (codes.isEmpty || codes.any((c) => c < 0 || c > 999)) return false;
    final cmd = 'input keyevent ${codes.join(' ')} >/dev/null 2>&1; echo k\n';
    for (var attempt = 0; attempt < 3; attempt++) {
      final shell = _keys ?? await _openKeys();
      if (shell == null) return false;
      if (_keys != shell) continue;
      // One not yet heard from may turn out never to start.
      final untried = _keysServer && !_keysAnswered;
      final ran = _ran = Completer<void>()..future.ignore();
      try {
        shell.stdin.write(cmd);
        await shell.stdin.flush().timeout(const Duration(seconds: 3));
      } catch (_) {
        _dropKeys(shell);
        continue;
      }
      try {
        await ran.future.timeout(const Duration(seconds: 5));
        if (_keys == shell) _keysAnswered = true;
        return true;
      } on ProcessException {
        if (untried) continue;
        return false;
      } catch (_) {
        _dropKeys(shell);
        return false;
      }
    }
    return false;
  }

  void _dropKeys(Process shell) {
    if (_keys == shell) _keys = null;
    shell.kill();
  }

  /// Ilona TV's KeyServer, from its installed APK: it injects in milliseconds,
  /// where `input` starts a runtime per line, most of a second on a TV. A TV
  /// whose Ilona TV has none gets the plain shell; Adb.kt does the same.
  static const keyServer =
      r'p=$(pm path tv.ilona.app | head -n 1); '
      r'CLASSPATH=${p#package:} exec app_process / tv.ilona.app.KeyServer';

  // One stream for every key; it says `k` once each line of keys ran.
  Future<Process?> _openKeys() async {
    final s = _serial, exe = tools.adbPath();
    if (s == null || exe == null) return null;
    final server = !_plainKeys;
    final Process p;
    try {
      p = await tools.start(exe, ['-s', s, 'shell', if (server) keyServer]);
    } on ProcessException {
      return null;
    }
    p.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((
      l,
    ) {
      if (l.trim() != 'k' || _keys != p) return;
      _ran?.complete();
      _ran = null;
    });
    p.stderr.drain<void>();
    p.stdin.done.catchError((_) {});
    p.exitCode.then((_) {
      if (_keys != p) return;
      _keys = null;
      // Ended before it ever answered: it did not start.
      if (_keysServer && !_keysAnswered) _plainKeys = true;
      _ran?.completeError(const ProcessException('adb', ['shell'], 'ended'));
      _ran = null;
    });
    _keysServer = server;
    _keysAnswered = false;
    return _keys = p;
  }

  @override
  Future<String?> install(String path) async {
    final s = _serial;
    if (s == null) return 'not connected';
    final r = await _run([
      '-s',
      s,
      'install',
      '-r',
      path,
    ], timeout: const Duration(minutes: 3));
    if (r.exitCode == 0 && r.output.contains('Success')) return null;
    return r.output.trim().isEmpty ? 'exit ${r.exitCode}' : r.output.trim();
  }

  @override
  Future<void> close() async {
    _gen++;
    for (final p in [..._running]) {
      p.kill();
    }
    _keys?.kill();
    _keys = null;
    final s = _serial;
    _serial = null;
    if (s != null) {
      await _run(['disconnect', s], timeout: const Duration(seconds: 5));
    }
  }
}

Future<bool> _tcpOpen(String host, int port) async {
  try {
    final s = await Socket.connect(
      host,
      port,
      timeout: const Duration(seconds: 5),
    );
    s.destroy();
    return true;
  } on SocketException {
    return false;
  }
}

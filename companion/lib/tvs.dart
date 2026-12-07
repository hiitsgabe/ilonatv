import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'adb.dart';
import 'desktop/host.dart';
import 'desktop/mdns.dart';
import 'tv_client.dart';
import 'version.dart';

class Tv {
  Tv({
    required this.host,
    required this.port,
    required this.name,
    this.token,
    this.pin,
    this.alias,
    this.found = false,
  });

  String host;
  int port;
  String name;
  String? token;

  /// The hash of the TV's certificate, kept from pairing; null from pairings
  /// made before HTTPS, which pair again.
  String? pin;

  String? alias;
  bool found;

  bool get pinned => token != null && pin != null;
  bool get pairedBeforeHttps => token != null && pin == null;

  // The TV's own name, or "Ilona TV on <model>" when it has none.
  String get label =>
      alias ?? (name.startsWith('Ilona TV on ') ? name.substring(12) : name);

  Map<String, Object?> toJson() => {
    'host': host,
    'port': port,
    'name': name,
    'token': token,
    'pin': pin,
    'alias': alias,
  };
}

Future<String> deviceName() async {
  if (isDesktop) return desktopName();
  try {
    return await Tvs._channel.invokeMethod<String>('deviceName') ?? 'Phone';
  } on PlatformException {
    return 'Phone';
  } on MissingPluginException {
    return 'Phone';
  }
}

/// The installed versionName, like 0.6.1; null when the platform can't say.
Future<String?> appVersion() async {
  if (isDesktop) return kVersion;
  try {
    return await Tvs._channel.invokeMethod<String>('appVersion');
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
}

/// The app's cache directory, where its update downloads.
Future<String> cacheDir() async =>
    (await Tvs._channel.invokeMethod<String>('cacheDir'))!;

/// Whether the person allowed the companion to install apps.
Future<bool> canInstall() async =>
    await Tvs._channel.invokeMethod<bool>('canInstall') ?? false;

/// Opens the setting that allows the companion to install apps.
Future<void> allowInstalls() =>
    Tvs._channel.invokeMethod<void>('allowInstalls');

/// Installs the APK at [path] over the companion after the system's confirm.
/// An update that went through ends this process, so the answer is only ever
/// why it did not (declined, a bad APK), or null.
Future<String?> installApk(String path) =>
    Tvs._channel.invokeMethod<String>('installApk', {'path': path});

Future<bool> openUrl(String url) async {
  if (isDesktop) return openUrlOnDesktop(url);
  try {
    return await Tvs._channel.invokeMethod<bool>('openUrl', url) ?? false;
  } on PlatformException {
    return false;
  } on MissingPluginException {
    return false;
  }
}

/// Whether the phone's volume rocker drives the TV ([Tvs.onVolumeKey]) rather
/// than the phone.
Future<void> hardwareVolume(bool on) async {
  if (isDesktop) return;
  try {
    await Tvs._channel.invokeMethod<void>('volumeKeys', on);
  } on PlatformException {
    return;
  } on MissingPluginException {
    return;
  }
}

/// Finds TVs where the host channel's NSD can't: the desktop app.
abstract interface class Discovery {
  void start(
    void Function(String name, String host, int port) found,
    void Function(String name) lost,
  );
  void stop();
}

class Tvs extends ChangeNotifier {
  Tvs({
    Discovery? discovery,
    Future<bool> Function(String token, String host, int port, String pin)?
    sameTv,
  }) : _discovery = discovery ?? (isDesktop ? MdnsDiscovery() : null),
       _sameTv = sameTv ?? _proves {
    _channel.setMethodCallHandler(_fromHost);
  }

  final Future<bool> Function(String token, String host, int port, String pin)
  _sameTv;

  static Future<bool> _proves(
    String token,
    String host,
    int port,
    String pin,
  ) async {
    final c = TvClient(host, port: port, token: token, pin: pin);
    try {
      return await c.proves();
    } finally {
      c.close();
    }
  }

  /// Null on Android, where MainActivity's NSD answers on the channel.
  final Discovery? _discovery;

  static const _key = 'tvs';
  static const _channel = MethodChannel('tv.ilona.companion/host');

  /// The rocker pressed while [hardwareVolume] is on: true for up.
  void Function(bool up)? onVolumeKey;

  final _paired = <String, Tv>{};
  final _seen = <String, Tv>{};
  final _hostByService = <String, String>{};

  List<Tv> get all {
    // A paired TV online is that name on this network: the same TV seen at
    // its other interface's address is not a second one.
    final online = {
      for (final t in _paired.values)
        if (t.found) t.name,
    };
    final unpaired = _seen.values.where(
      (t) => !_paired.containsKey(t.host) && !online.contains(t.name),
    );
    return [..._paired.values, ...unpaired];
  }

  Future<void> load() async {
    final raw = (await SharedPreferences.getInstance()).getString(_key);
    _paired.clear();
    if (raw != null) {
      try {
        for (final e in jsonDecode(raw) as List) {
          try {
            final m = e as Map<String, dynamic>;
            final tv = Tv(
              host: m['host'] as String,
              port: m['port'] as int,
              name: m['name'] as String,
              token: m['token'] as String?,
              pin: m['pin'] as String?,
              alias: m['alias'] as String?,
              found: _seen.containsKey(m['host']),
            );
            _paired[tv.host] = tv;
          } on TypeError {
            continue;
          }
        }
      } on FormatException {
        _paired.clear();
      } on TypeError {
        _paired.clear();
      }
    }
    notifyListeners();
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode(_paired.values.map((t) => t.toJson()).toList()),
    );
  }

  /// [replacing] is the old card this pairing was asked from. It goes when it
  /// is this TV by its network name, unique on the network, as its pre-HTTPS
  /// token can no longer prove it; a QR of another TV scanned from it leaves it.
  Future<void> savePaired(
    Tv tv,
    String token, {
    String? pin,
    Tv? replacing,
  }) async {
    // The same TV paired again, at a new address or its other interface,
    // still proves an old token: that card is this one now.
    final others = [
      for (final t in _paired.values)
        if (t.host != tv.host && t.token != null) t,
    ];
    final same = await Future.wait([
      for (final t in others)
        if (t == replacing && t.name == tv.name)
          Future.value(true)
        else if (pin == null)
          Future.value(false)
        else
          _sameTv(t.token!, tv.host, tv.port, pin),
    ]);
    String? alias = replacing?.host == tv.host ? replacing?.alias : null;
    for (var i = 0; i < others.length; i++) {
      final t = others[i];
      if (!same[i] || _paired[t.host] != t) continue;
      alias ??= t.alias;
      _paired.remove(t.host);
      await Adb.moved(t.host, tv.host);
    }
    _paired[tv.host] = Tv(
      host: tv.host,
      port: tv.port,
      name: tv.name,
      token: token,
      pin: pin,
      alias: alias ?? _paired[tv.host]?.alias,
      // A QR may name an address other than the one discovery resolved (the
      // TV's other interface): the name still says it is on this network.
      found:
          _seen.containsKey(tv.host) ||
          _seen.values.any((t) => t.name == tv.name),
    );
    await _save();
    notifyListeners();
  }

  Future<void> rename(String host, String alias) async {
    final t = _paired[host];
    if (t == null) return;
    final a = alias.trim();
    t.alias = a.isEmpty ? null : a;
    await _save();
    notifyListeners();
  }

  Future<void> forget(String host) async {
    _paired.remove(host);
    await _save();
    notifyListeners();
  }

  bool _wanted = false;
  bool _running = false;
  int _held = 0;

  void startDiscovery() {
    _wanted = true;
    _apply();
  }

  void stopDiscovery() {
    _wanted = false;
    _apply();
  }

  /// Pages that have no use for found TVs (the remote, the installer, a hidden app) hold discovery off,
  /// each with one hold() and one release(); a counter, since one may replace another.
  void hold() {
    _held++;
    _apply();
  }

  void release() {
    _held--;
    _apply();
  }

  void _apply() {
    final on = _wanted && _held == 0;
    if (on == _running) return;
    _running = on;
    final d = _discovery;
    if (on) {
      d == null
          ? _channel.invokeMethod<void>('discoverStart')
          : d.start(_found, _lost);
      return;
    }
    d == null ? _channel.invokeMethod<void>('discoverStop') : d.stop();
    _seen.clear();
    _asked.clear();
    _hostByService.clear();
    for (final t in _paired.values) {
      t.found = false;
    }
    // A hold() can come from a page's initState, mid-build, where listeners may not rebuild yet.
    scheduleMicrotask(notifyListeners);
  }

  Future<void> _fromHost(MethodCall call) async {
    final a = call.arguments as Map;
    if (call.method == 'volumeKey') return onVolumeKey?.call(a['up'] == true);
    final name = a['name'] as String;
    if (call.method == 'found') {
      _found(name, a['host'] as String, a['port'] as int);
    } else if (call.method == 'lost') {
      _lost(name);
    }
  }

  void _found(String name, String host, int port) {
    if (!_running) return;
    final paired = _paired[host];
    if (paired == null) {
      if (_asked.add(host)) {
        _moves = _moves
            .then((_) => _followMove(host, port))
            .catchError((Object _) {});
      }
    } else {
      paired.port = port;
      paired.found = true;
      if (paired.name != name) {
        paired.name = name;
        _save().ignore();
      }
    }
    // The old address of the same TV is not a second TV.
    _seen.removeWhere((h, t) => h != host && t.name == name);
    _seen[host] = Tv(host: host, port: port, name: name, found: true);
    _hostByService[name] = host;
    notifyListeners();
  }

  // Unpaired addresses already asked, once per discovery run.
  final _asked = <String>{};
  // One at a time, so a TV found at both its interfaces moves once.
  Future<void> _moves = Future.value();

  /// A TV can answer from another address than the one it was paired at: its
  /// Wi-Fi and Ethernet interfaces, or a new DHCP lease. An offline paired TV
  /// whose token the TV there proves is the same TV: it moves, and so does the
  /// ADB this phone had with it, whose allow is per key, not address.
  Future<void> _followMove(String host, int port) async {
    for (final t in _paired.values.toList()) {
      final token = t.token, pin = t.pin;
      if (token == null || pin == null || t.found) continue;
      if (!await _sameTv(token, host, port, pin)) continue;
      if (!_running || _paired.containsKey(host) || _paired[t.host] != t) {
        return;
      }
      final from = t.host;
      _paired.remove(from);
      t
        ..host = host
        ..port = port
        ..found = _seen.containsKey(host);
      _paired[host] = t;
      await _save();
      await Adb.moved(from, host);
      notifyListeners();
      return;
    }
  }

  void _lost(String name) {
    if (!_running) return;
    final host = _hostByService.remove(name);
    if (host == null) return;
    _seen.remove(host);
    for (final t in _paired.values) {
      if (t.host == host || t.name == name) t.found = false;
    }
    notifyListeners();
  }
}

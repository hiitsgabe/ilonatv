import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ilonatv_companion/adb.dart';
import 'package:ilonatv_companion/tvs.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('tv.ilona.companion/host');
  final calls = <String>[];

  Future<void> native(String method, Map<String, Object?> args) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall(method, args)),
          (_) {},
        );
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (c) async {
          calls.add(c.method);
          return null;
        });
  });

  Future<Tvs> make({bool same = true}) async {
    final tvs = Tvs(sameTv: (_, _, _, _) async => same);
    await tvs.load();
    tvs.startDiscovery();
    return tvs;
  }

  test('a found TV is listed unpaired and lost removes it', () async {
    final tvs = await make();
    await native('found', {
      'name': 'Ilona TV on X',
      'host': '10.0.0.5',
      'port': 8642,
    });
    expect(tvs.all.single.token, isNull);
    expect(tvs.all.single.found, isTrue);
    await native('lost', {'name': 'Ilona TV on X'});
    expect(tvs.all, isEmpty);
    tvs.stopDiscovery();
    expect(calls, ['discoverStart', 'discoverStop']);
  });

  test('savePaired persists and a reload keeps it', () async {
    final tvs = await make();
    await tvs.savePaired(
      Tv(host: '10.0.0.5', port: 8642, name: 'Living'),
      'tok',
      pin: 'p',
    );
    final again = Tvs();
    await again.load();
    expect(again.all.single.token, 'tok');
    expect(again.all.single.found, isFalse);
  });

  test('the same host found and paired appears once, paired', () async {
    final tvs = await make();
    await tvs.savePaired(
      Tv(host: '10.0.0.5', port: 8642, name: 'Living'),
      'tok',
      pin: 'p',
    );
    await native('found', {
      'name': 'Ilona TV on X',
      'host': '10.0.0.5',
      'port': 8642,
    });
    expect(tvs.all.length, 1);
    expect(tvs.all.single.token, 'tok');
    expect(tvs.all.single.found, isTrue);
  });

  test('a paired TV found at another address moves, not duplicates', () async {
    final tvs = await make();
    await tvs.savePaired(
      Tv(host: '10.0.0.5', port: 8642, name: 'Living'),
      'tok',
      pin: 'p',
    );
    await native('found', {'name': 'Living', 'host': '10.0.0.9', 'port': 8643});
    await pumpEventQueue();
    expect(tvs.all.length, 1);
    expect(tvs.all.single.host, '10.0.0.9');
    expect(tvs.all.single.port, 8643);
    expect(tvs.all.single.token, 'tok');
    expect(tvs.all.single.found, isTrue);
  });

  test('a same-named TV that refuses the token is another TV', () async {
    final tvs = await make(same: false);
    await tvs.savePaired(
      Tv(host: '10.0.0.5', port: 8642, name: 'Living'),
      'tok',
      pin: 'p',
    );
    await native('found', {'name': 'Living', 'host': '10.0.0.9', 'port': 8642});
    await pumpEventQueue();
    expect(tvs.all.length, 2);
    expect(tvs.all.first.host, '10.0.0.5');
    expect(tvs.all.first.found, isFalse);
    expect(tvs.all.last.token, isNull);
  });

  test('a moved TV keeps the ADB it allowed', () async {
    SharedPreferences.setMockInitialValues({
      'adbHosts': ['10.0.0.5'],
    });
    final tvs = await make();
    await tvs.savePaired(
      Tv(host: '10.0.0.5', port: 8642, name: 'Living'),
      'tok',
      pin: 'p',
    );
    await native('found', {'name': 'Living', 'host': '10.0.0.9', 'port': 8642});
    await pumpEventQueue();
    expect(await Adb().knows('10.0.0.9'), isTrue);
    expect(await Adb().knows('10.0.0.5'), isFalse);
  });

  test('a TV found at both its interfaces ends online at the last', () async {
    final tvs = await make();
    await tvs.savePaired(
      Tv(host: '10.0.0.5', port: 8642, name: 'Living'),
      'tok',
      pin: 'p',
    );
    await native('found', {'name': 'Living', 'host': '10.0.0.9', 'port': 8642});
    await native('found', {
      'name': 'Living',
      'host': '10.0.0.10',
      'port': 8642,
    });
    await pumpEventQueue();
    expect(tvs.all.length, 1);
    expect(tvs.all.single.host, '10.0.0.10');
    expect(tvs.all.single.found, isTrue);
  });

  test('pairing keeps another TV that does not prove its token', () async {
    final tvs = await make(same: false);
    await tvs.savePaired(
      Tv(host: '10.0.0.5', port: 8642, name: 'Ilona TV'),
      'a',
      pin: 'p',
    );
    await tvs.savePaired(
      Tv(host: '10.0.0.9', port: 8642, name: 'Ilona TV'),
      'b',
      pin: 'p',
    );
    expect(tvs.all.length, 2);
  });

  test(
    'pairing again from an old card replaces it and keeps its name',
    () async {
      SharedPreferences.setMockInitialValues({
        'tvs': '[{"host":"10.0.0.5","port":8642,"name":"Living","token":"old","alias":"Sala"}]',
      });
      final tvs = await make(same: false);
      final old = tvs.all.single;
      expect(old.pairedBeforeHttps, isTrue);
      await tvs.savePaired(
        Tv(host: '10.0.0.9', port: 8642, name: 'Living'),
        'new',
        pin: 'p',
        replacing: old,
      );
      expect(tvs.all.length, 1);
      final now = tvs.all.single;
      expect((now.host, now.token, now.pin), ('10.0.0.9', 'new', 'p'));
      expect(now.label, 'Sala');
      expect(now.pairedBeforeHttps, isFalse);
    },
  );

  test('another TV paired from an old card leaves the old card', () async {
    SharedPreferences.setMockInitialValues({
      'tvs': '[{"host":"10.0.0.5","port":8642,"name":"Living","token":"old"}]',
    });
    final tvs = await make(same: false);
    await tvs.savePaired(
      Tv(host: '10.0.0.9', port: 8642, name: 'Bedroom'),
      'new',
      pin: 'p',
      replacing: tvs.all.single,
    );
    expect(tvs.all.map((t) => t.host), ['10.0.0.5', '10.0.0.9']);
  });

  test(
    'a card paired before HTTPS is never followed to a new address',
    () async {
      SharedPreferences.setMockInitialValues({
        'tvs':
            '[{"host":"10.0.0.5","port":8642,"name":"Living","token":"old"}]',
      });
      final tvs = await make();
      await native('found', {
        'name': 'Living',
        'host': '10.0.0.9',
        'port': 8642,
      });
      await pumpEventQueue();
      expect(tvs.all.first.host, '10.0.0.5');
    },
  );

  test('rename is kept, and an empty name goes back to the TV\'s', () async {
    final tvs = await make();
    await tvs.savePaired(
      Tv(host: '10.0.0.5', port: 8642, name: 'Ilona TV on Living'),
      'tok',
      pin: 'p',
    );
    await tvs.rename('10.0.0.5', '  Sala ');
    final again = Tvs();
    await again.load();
    expect(again.all.single.label, 'Sala');
    await again.rename('10.0.0.5', '');
    expect(again.all.single.label, 'Living');
  });

  test('a moved address is saved', () async {
    final tvs = await make();
    await tvs.savePaired(
      Tv(host: '10.0.0.5', port: 8642, name: 'Living'),
      'tok',
      pin: 'p',
    );
    await native('found', {'name': 'Living', 'host': '10.0.0.9', 'port': 8642});
    await pumpEventQueue();
    final again = Tvs();
    await again.load();
    expect(again.all.single.host, '10.0.0.9');
    expect(again.all.single.token, 'tok');
  });

  test('a found TV at a new address replaces its old entry', () async {
    final tvs = await make();
    await native('found', {'name': 'Living', 'host': '10.0.0.5', 'port': 8642});
    await native('found', {'name': 'Living', 'host': '10.0.0.9', 'port': 8642});
    expect(tvs.all.length, 1);
    expect(tvs.all.single.host, '10.0.0.9');
  });

  test(
    'pairing a TV already found at another address marks it online',
    () async {
      final tvs = await make();
      await native('found', {
        'name': 'Living',
        'host': '10.0.0.9',
        'port': 8642,
      });
      await tvs.savePaired(
        Tv(host: '10.0.0.5', port: 8642, name: 'Living'),
        'tok',
        pin: 'p',
      );
      expect(tvs.all.length, 1);
      expect(tvs.all.single.token, 'tok');
      expect(tvs.all.single.found, isTrue);
    },
  );

  test('pairing the same TV at a new address replaces the old entry', () async {
    final tvs = await make();
    await tvs.savePaired(
      Tv(host: '10.0.0.5', port: 8642, name: 'Living'),
      'old',
      pin: 'p',
    );
    await tvs.savePaired(
      Tv(host: '10.0.0.9', port: 8642, name: 'Living'),
      'new',
      pin: 'p',
    );
    expect(tvs.all.length, 1);
    expect(tvs.all.single.host, '10.0.0.9');
    expect(tvs.all.single.token, 'new');
  });

  test('paired come before found-unpaired', () async {
    final tvs = await make();
    await native('found', {'name': 'A', 'host': '10.0.0.1', 'port': 8642});
    await tvs.savePaired(
      Tv(host: '10.0.0.2', port: 8642, name: 'B'),
      'tok',
      pin: 'p',
    );
    expect(tvs.all.map((t) => t.host), ['10.0.0.2', '10.0.0.1']);
  });

  test('forget removes it, also from storage', () async {
    final tvs = await make();
    await tvs.savePaired(
      Tv(host: '10.0.0.5', port: 8642, name: 'Living'),
      'tok',
      pin: 'p',
    );
    await tvs.forget('10.0.0.5');
    expect(tvs.all, isEmpty);
    final again = Tvs();
    await again.load();
    expect(again.all, isEmpty);
  });

  test('forget keeps a TV that is still on the network, unpaired', () async {
    final tvs = await make();
    await native('found', {'name': 'A', 'host': '10.0.0.1', 'port': 8642});
    await tvs.savePaired(
      Tv(host: '10.0.0.1', port: 8642, name: 'A'),
      'tok',
      pin: 'p',
    );
    await tvs.forget('10.0.0.1');
    expect(tvs.all.single.token, isNull);
  });

  test('unparseable saved data loads as no TVs', () async {
    SharedPreferences.setMockInitialValues({'tvs': 'x{'});
    final tvs = Tvs();
    await tvs.load();
    expect(tvs.all, isEmpty);
  });

  test('a bad entry is skipped, the good ones stay', () async {
    SharedPreferences.setMockInitialValues({
      'tvs': '[{"host":"h"},5,{"host":"10.0.0.9","port":8642,"name":"N","token":"t"}]',
    });
    final tvs = Tvs();
    await tvs.load();
    expect(tvs.all.map((t) => t.host), ['10.0.0.9']);
  });

  test('a non-list value loads as no TVs', () async {
    SharedPreferences.setMockInitialValues({'tvs': '{"a":1}'});
    final tvs = Tvs();
    await tvs.load();
    expect(tvs.all, isEmpty);
  });

  test(
    'the volume rocker reaches the listener, with discovery off too',
    () async {
      final tvs = Tvs();
      final got = <bool>[];
      tvs.onVolumeKey = got.add;
      await native('volumeKey', {'up': true});
      await native('volumeKey', {'up': false});
      expect(got, [true, false]);
      await hardwareVolume(true);
      expect(calls, ['volumeKeys']);
    },
  );

  test('a found after discovery stopped is ignored', () async {
    final tvs = await make();
    tvs.stopDiscovery();
    await native('found', {'name': 'A', 'host': '10.0.0.1', 'port': 8642});
    expect(tvs.all, isEmpty);
  });
}

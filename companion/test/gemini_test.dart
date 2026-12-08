import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ilonatv_companion/gemini.dart';

Map<String, Object?> _recipe(List<String> models) => {
  'key': 'K',
  'revision': 'R',
  'prompt': 'P',
  'tools': [
    {'type': 'google_search'},
    {'type': 'function', 'name': 'set_timer'},
  ],
  'models': [
    for (final m in models) {'id': m, 'thinking': 'minimal'},
  ],
};

String _call(String name, Map args) => jsonEncode({
  'steps': [
    {'type': 'thought'},
    {'type': 'function_call', 'id': 'c1', 'name': name, 'arguments': args},
  ],
});

String _text(String text) => jsonEncode({
  'steps': [
    {'type': 'google_search_call'},
    {
      'type': 'model_output',
      'content': [
        {'type': 'text', 'text': text},
      ],
    },
  ],
});

void main() {
  final wav = Uint8List(10);

  test('a function call comes back with its arguments; a grounded answer as '
      'its text, the search steps skipped', () {
    final call = answerOf(_call('set_timer', {'seconds': 60, 'say': 'Ok'}))!;
    expect((call.call, call.args['seconds']), ('set_timer', 60));
    expect(answerOf(_text('Sunny, 25 °C.'))!.text, 'Sunny, 25 °C.');
    expect(
      answerOf(
        jsonEncode({
          'steps': [
            {'type': 'function_call', 'name': 'x', 'arguments': '{"a":1}'},
          ],
        }),
      )!.args,
      {'a': 1},
    );
  });

  test('a busy model hands over to the next, and rests a while', () async {
    final asked = <String>[];
    final g = Gemini(
      post: (uri, headers, body) async {
        final m = (jsonDecode(body) as Map)['model'] as String;
        asked.add(m);
        expect(headers['x-goog-api-key'], 'K');
        expect(headers['Api-Revision'], 'R');
        return m == 'busy-a' ? (503, '{}') : (200, _text('Hi'));
      },
    );
    expect((await g.ask(_recipe(['busy-a', 'b']), wav)).text, 'Hi');
    expect((await g.ask(_recipe(['busy-a', 'b']), wav)).text, 'Hi');
    expect(asked, ['busy-a', 'b', 'b']);
  });

  test('what a model refuses goes: the thinking level, then Google Search; '
      'remembered for it', () async {
    final bodies = <Map>[];
    final g = Gemini(
      post: (uri, headers, body) async {
        final b = jsonDecode(body) as Map;
        bodies.add(b);
        final search = (b['tools'] as List).any(
          (t) => t['type'] == 'google_search',
        );
        return search ? (400, '{}') : (200, _text('Ok'));
      },
    );
    expect((await g.ask(_recipe(['trim-m']), wav)).text, 'Ok');
    expect(bodies.map((b) => b.containsKey('generation_config')), [
      true,
      false,
      false,
    ]);
    bodies.clear();
    await g.ask(_recipe(['trim-m']), wav);
    expect(bodies, hasLength(1));
  });

  test('a bad key is said at once, no other model tried', () async {
    var n = 0;
    final g = Gemini(
      post: (uri, headers, body) async {
        n++;
        return (403, '{"error":{"message":"API key not valid"}}');
      },
    );
    final a = await g.ask(_recipe(['k1', 'k2']), wav);
    expect((a.failed, a.text, n), (true, '⚠ API key not valid', 1));
  });

  test('wavOf: a 44-byte header, then the PCM', () {
    final w = wavOf(Uint8List.fromList([1, 2, 3, 4]), 16000);
    expect(String.fromCharCodes(w.sublist(0, 4)), 'RIFF');
    expect(ByteData.sublistView(w).getUint32(24, Endian.little), 16000);
    expect(w.sublist(44), [1, 2, 3, 4]);
  });
}

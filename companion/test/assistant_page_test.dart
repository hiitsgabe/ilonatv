import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ilonatv_companion/gemini.dart';
import 'package:ilonatv_companion/tv_client.dart';
import 'package:ilonatv_companion/ui/assistant_page.dart';

class _Tv extends TvClient {
  _Tv() : super('1.2.3.4');
  final states = <String>[];
  Map<String, Object?>? answer;
  TvResult<Map> recipe = const Ok({
    'key': 'K',
    'prompt': 'P',
    'tools': [],
    'models': [
      {'id': 'm'},
    ],
    'color': 0xFFFF5500,
  });
  TvResult<void> sent = const Ok(null);

  @override
  Future<TvResult<Map>> assistantRecipe() async => recipe;

  @override
  Future<TvResult<void>> assistant(
    String state, [
    Map<String, Object?>? answer,
  ]) async {
    states.add(state);
    if (answer != null) this.answer = answer;
    return state == 'answer' ? sent : const Ok(null);
  }
}

class _Mic implements Mic {
  final out = StreamController<Uint8List>();
  var stopped = 0;

  @override
  Future<bool> allowed() async => true;

  @override
  Future<Stream<Uint8List>> start() async => out.stream;

  @override
  Future<void> stop() async => stopped++;
}

// Half a second of loud 16-bit samples.
Uint8List _speech() {
  final b = ByteData(16000);
  for (var i = 0; i < 8000; i++) {
    b.setInt16(i * 2, i.isEven ? 3000 : -3000, Endian.little);
  }
  return b.buffer.asUint8List();
}

// The orb never stops turning, so no pumpAndSettle.
Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 10; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  Future<(_Tv, _Mic)> open(
    WidgetTester t,
    Future<(int, String)> Function(Map body) gemini,
  ) async {
    final tv = _Tv();
    final mic = _Mic();
    await t.pumpWidget(
      MaterialApp(
        home: AssistantPage(
          client: tv,
          mic: mic,
          gemini: Gemini(post: (u, h, b) => gemini(jsonDecode(b) as Map)),
          endSilence: Duration.zero,
        ),
      ),
    );
    await t.pump();
    return (tv, mic);
  }

  testWidgets('the phone records, asks Gemini with the TV\'s recipe, and the '
      'TV gets each step and the call to act on', (t) async {
    final (tv, mic) = await open(t, (body) async {
      expect(body['model'], 'm');
      return (
        200,
        jsonEncode({
          'steps': [
            {
              'type': 'function_call',
              'name': 'set_timer',
              'arguments': {'seconds': 600, 'say': 'Timer de 10 minutos.'},
            },
          ],
        }),
      );
    });
    expect(tv.states, ['listening']);
    mic.out.add(_speech());
    await settle(t);
    expect(tv.states, ['listening', 'thinking', 'answer']);
    expect(tv.answer, {
      'text': '',
      'call': 'set_timer',
      'args': {'seconds': 600, 'say': 'Timer de 10 minutos.'},
    });
    expect(mic.stopped, 1);
    expect(find.text('Timer de 10 minutos.'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    expect(
      tv.states.last,
      'answer',
      reason: 'an answered turn is not cancelled',
    );
  });

  testWidgets('silence asks nothing; leaving takes the TV\'s overlay down', (
    t,
  ) async {
    var asked = false;
    final (tv, mic) = await open(t, (_) async {
      asked = true;
      return (200, '{}');
    });
    mic.out.add(Uint8List(16000));
    await t.tap(find.byKey(const Key('orb')));
    await settle(t);
    expect(asked, isFalse);
    expect(find.byKey(const Key('assistant-text')), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    expect(tv.states.last, 'cancel');
  });

  testWidgets('a TV whose assistant service is off says so', (t) async {
    final (tv, mic) = await open(
      t,
      (_) async => (
        200,
        jsonEncode({
          'steps': [
            {
              'type': 'model_output',
              'content': [
                {'type': 'text', 'text': 'Oi'},
              ],
            },
          ],
        }),
      ),
    );
    tv.sent = const Refused(409, 'noAssistant');
    mic.out.add(_speech());
    await settle(t);
    expect(find.textContaining('Mic button opens Ilona TV'), findsOneWidget);
  });
}

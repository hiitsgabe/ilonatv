import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const _interactions =
    'https://generativelanguage.googleapis.com/v1beta/interactions';

/// Gemini's turn: text to show and speak, or one of the TV's tools to run,
/// with its arguments. The TV acts on either (POST /api/assistant).
class GeminiAnswer {
  const GeminiAnswer(this.text, {this.call, this.args = const {}});
  final String text;
  final String? call;
  final Map<String, Object?> args;

  bool get failed => text.startsWith('⚠');

  Map<String, Object?> toJson() => {'text': text, 'call': call, 'args': args};
}

/// One POST: its status (0 when it never got one) and its body.
typedef GeminiPost = Future<(int, String)> Function(
  Uri uri,
  Map<String, String> headers,
  String body,
);

/// Asks Gemini about [wav] the way the TV does, from the TV's recipe
/// (GET /api/assistant): its key, prompt and tools, and its models in order.
/// A busy model (the free tier's often are) hands over to the next; what a
/// model refuses (the thinking level, then Google Search beside the
/// functions) is dropped for it. Android's GeminiAssistant.ask, in Dart.
class Gemini {
  Gemini({GeminiPost? post}) : _post = post ?? _httpPost;

  final GeminiPost _post;
  static final _restUntil = <String, DateTime>{};
  static final _trimmed = <String, int>{};

  Future<GeminiAnswer> ask(Map recipe, Uint8List wav) async {
    final key = recipe['key'];
    final prompt = recipe['prompt'];
    final tools = recipe['tools'];
    final models = recipe['models'];
    if (key is! String || prompt is! String || tools is! List) {
      return const GeminiAnswer('⚠ recipe');
    }
    final audio = base64Encode(wav);
    final list = [
      for (final m in models is List ? models : const [])
        if (m is Map && m['id'] is String) m,
    ];
    var last = '⚠ busy';
    for (final (n, m) in list.indexed) {
      final id = m['id'] as String;
      final thinking = m['thinking'];
      if (_busy(id) && n < list.length - 1) continue;
      var trim = _trimmed[id] ?? 0;
      (int, String) r;
      while (true) {
        final body = {
          'model': id,
          'input': [
            {'type': 'text', 'text': prompt},
            {'type': 'audio', 'data': audio, 'mime_type': 'audio/wav'},
          ],
          'tools': trim < 2
              ? tools
              : [
                  for (final t in tools)
                    if (t is! Map || t['type'] != 'google_search') t,
                ],
          if (trim == 0 && thinking is String)
            'generation_config': {'thinking_level': thinking},
        };
        r = await _post(Uri.parse(_interactions), {
          'Content-Type': 'application/json',
          'x-goog-api-key': key,
          if (recipe['revision'] is String)
            'Api-Revision': recipe['revision'] as String,
        }, jsonEncode(body));
        if (r.$1 != 400 || trim == 2) break;
        trim++;
      }
      final (code, text) = r;
      if (code >= 200 && code < 300) {
        _trimmed[id] = trim;
        return answerOf(text) ?? const GeminiAnswer('⚠ no answer');
      }
      last = '⚠ ${_error(text) ?? (code == 0 ? text : 'HTTP $code')}';
      // A bad key or a bad request would fail on every model.
      final standIn =
          code == 0 || code == 404 || code == 408 || code == 429 || code >= 500;
      if (!standIn) return GeminiAnswer(last);
      _restUntil[id] = DateTime.now().add(
        code == 404 ? const Duration(days: 1) : const Duration(minutes: 3),
      );
    }
    return GeminiAnswer(last);
  }

  static bool _busy(String id) =>
      _restUntil[id]?.isAfter(DateTime.now()) ?? false;

  static String? _error(String json) {
    try {
      final m = (jsonDecode(json) as Map)['error']['message'] as String;
      return m.length > 120 ? m.substring(0, 120) : m;
    } catch (_) {
      return null;
    }
  }
}

/// The first function call in an Interactions response, else the text of its
/// model_output steps; the search steps before a grounded answer are skipped.
GeminiAnswer? answerOf(String json) {
  try {
    final steps = (jsonDecode(json) as Map)['steps'] as List;
    final out = StringBuffer();
    for (final step in steps) {
      if (step is! Map) continue;
      switch (step['type']) {
        case 'function_call':
          final a = step['arguments'];
          final args = a is Map
              ? a
              : a is String
              ? (jsonDecode(a) as Map)
              : const {};
          return GeminiAnswer(
            '',
            call: step['name'] as String?,
            args: args.cast<String, Object?>(),
          );
        case 'model_output':
          for (final part in step['content'] as List? ?? const []) {
            if (part is Map && part['type'] == 'text') out.write(part['text']);
          }
      }
    }
    final text = out.toString().trim();
    return text.isEmpty ? null : GeminiAnswer(text);
  } catch (_) {
    return null;
  }
}

/// 16-bit mono PCM at [rate] in a WAV container, for Gemini's audio/wav.
Uint8List wavOf(Uint8List pcm, int rate) {
  final h = ByteData(44);
  void ascii(int at, String s) {
    for (var i = 0; i < 4; i++) {
      h.setUint8(at + i, s.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  h.setUint32(4, 36 + pcm.length, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  h.setUint32(16, 16, Endian.little);
  h.setUint16(20, 1, Endian.little);
  h.setUint16(22, 1, Endian.little);
  h.setUint32(24, rate, Endian.little);
  h.setUint32(28, rate * 2, Endian.little);
  h.setUint16(32, 2, Endian.little);
  h.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  h.setUint32(40, pcm.length, Endian.little);
  return Uint8List.fromList([...h.buffer.asUint8List(), ...pcm]);
}

Future<(int, String)> _httpPost(
  Uri uri,
  Map<String, String> headers,
  String body,
) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final req = await client.postUrl(uri);
    headers.forEach(req.headers.set);
    req.add(utf8.encode(body));
    final res = await req.close().timeout(const Duration(seconds: 15));
    final text = await res
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 15));
    return (res.statusCode, text);
  } on Object catch (e) {
    return (0, e is TimeoutException ? 'timeout' : 'network');
  } finally {
    client.close(force: true);
  }
}

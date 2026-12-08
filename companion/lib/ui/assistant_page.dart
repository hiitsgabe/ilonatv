import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:record/record.dart';

import '../gemini.dart';
import '../i18n.dart';
import '../tv_client.dart';

const _rate = 16000;

/// The phone's microphone as 16 kHz 16-bit mono PCM.
abstract interface class Mic {
  Future<bool> allowed();
  Future<Stream<Uint8List>> start();
  Future<void> stop();
}

/// A recorder per question: one disposed cannot start again.
class RecordMic implements Mic {
  AudioRecorder? _r;

  @override
  Future<bool> allowed() async {
    final r = AudioRecorder();
    try {
      return await r.hasPermission();
    } finally {
      await r.dispose();
    }
  }

  @override
  Future<Stream<Uint8List>> start() => (_r = AudioRecorder()).startStream(
    const RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: _rate,
      numChannels: 1,
      noiseSuppress: true,
    ),
  );

  @override
  Future<void> stop() async {
    final r = _r;
    _r = null;
    await r?.stop();
    await r?.dispose();
  }
}

enum _Stage { listening, thinking, done }

/// The TV's assistant, asked from the phone: the TV's orb and words over a
/// dark screen. The phone records until a pause after speech, asks Gemini
/// with the TV's recipe, and the TV shows, speaks and does the answer on its
/// own overlay, which shows each step meanwhile.
class AssistantPage extends StatefulWidget {
  const AssistantPage({
    super.key,
    required this.client,
    this.mic,
    this.gemini,
    this.speakRms = 700,
    this.endSilence = const Duration(milliseconds: 1100),
  });

  final TvClient client;
  final Mic? mic;
  final Gemini? gemini;

  /// Loudness that counts as speech, and the pause after it that ends it.
  final double speakRms;
  final Duration endSilence;

  @override
  State<AssistantPage> createState() => _AssistantPageState();
}

class _AssistantPageState extends State<AssistantPage> {
  late final Mic _mic = widget.mic ?? RecordMic();
  late final Gemini _gemini = widget.gemini ?? Gemini();
  final _level = ValueNotifier<double>(0);
  Future<TvResult<Map>>? _recipe;
  StreamSubscription<Uint8List>? _sub;
  Timer? _cap;
  var _pcm = BytesBuilder(copy: false);
  var _stage = _Stage.listening;
  String? _text;
  Color _color = const Color(0xFF4F8CFF);
  DateTime? _spoke;
  var _answered = false;
  var _recording = false;

  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void dispose() {
    _cap?.cancel();
    _sub?.cancel();
    if (_recording) _mic.stop();
    if (!_answered) widget.client.assistant('cancel');
    _level.dispose();
    super.dispose();
  }

  Future<void> _listen() async {
    // Asked while the person talks, so the answer never waits on it.
    _recipe = widget.client.assistantRecipe()
      ..then((r) {
        if (r case Ok(:final value) when value['color'] is int && mounted) {
          setState(() => _color = Color(value['color'] as int));
        }
      });
    setState(() {
      _stage = _Stage.listening;
      _text = null;
      _answered = false;
    });
    if (!await _mic.allowed()) return _show(t('micDenied'));
    if (!mounted) return;
    HapticFeedback.lightImpact();
    unawaited(widget.client.assistant('listening'));
    _pcm = BytesBuilder(copy: false);
    _spoke = null;
    _recording = true;
    final stream = await _mic.start();
    if (!mounted) return;
    _sub = stream.listen(_heard);
    _cap = Timer(const Duration(seconds: 10), _ask);
  }

  void _heard(Uint8List chunk) {
    _pcm.add(chunk);
    final s = ByteData.sublistView(chunk);
    var sum = 0.0;
    final n = chunk.length ~/ 2;
    for (var i = 0; i < n; i++) {
      final v = s.getInt16(i * 2, Endian.little);
      sum += v * v;
    }
    final rms = n == 0 ? 0.0 : sqrt(sum / n);
    _level.value =
        _level.value * 0.6 + ((rms - 150) / 4000).clamp(0.0, 1.0) * 0.4;
    final now = DateTime.now();
    if (rms > widget.speakRms) _spoke = now;
    if (_spoke != null && now.difference(_spoke!) >= widget.endSilence) _ask();
  }

  Future<void> _ask() async {
    if (_stage != _Stage.listening || !_recording) return;
    _cap?.cancel();
    // Not awaited: this runs inside the stream's own listener.
    unawaited(_sub?.cancel());
    _sub = null;
    _recording = false;
    await _mic.stop();
    _level.value = 0;
    final pcm = _pcm.takeBytes();
    if (!mounted) return;
    // Less than ~0.3 s of speech: nothing useful was said.
    if (_spoke == null || pcm.length < _rate * 2 * 3 ~/ 10) {
      unawaited(widget.client.assistant('cancel'));
      return _show(t('heardNothing'));
    }
    setState(() => _stage = _Stage.thinking);
    unawaited(widget.client.assistant('thinking'));
    final recipe = await _recipe!;
    if (!mounted) return;
    final Map r;
    switch (recipe) {
      case Ok(:final value):
        r = value;
      case Refused(error: 'noKey'):
        return _show(t('assistantNoKey'));
      case Refused(status: 404):
        return _show(t('tvTooOld'));
      default:
        return _show(t('cantReach'));
    }
    final answer = await _gemini.ask(r, wavOf(pcm, _rate));
    if (!mounted) return;
    final sent = await widget.client.assistant('answer', answer.toJson());
    if (!mounted) return;
    _answered = true;
    if (sent case Refused(error: 'noAssistant')) {
      return _show(t('assistantOff'));
    }
    final say = answer.args['say'];
    _show(switch (answer) {
      GeminiAnswer(call: null) => answer.text,
      _ when say is String && say.isNotEmpty => say,
      _ => t('onTv'),
    });
  }

  void _show(String text) {
    if (!mounted) return;
    setState(() {
      _stage = _Stage.done;
      _text = text;
    });
  }

  void _tapOrb() => switch (_stage) {
    _Stage.listening => _ask(),
    _Stage.thinking => null,
    _Stage.done => _listen(),
  };

  @override
  Widget build(BuildContext context) {
    final status = switch (_stage) {
      _Stage.listening => t('listening'),
      _Stage.thinking => t('thinking'),
      _Stage.done => t('askAgain'),
    };
    return Scaffold(
      backgroundColor: const Color(0xF2000000),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        leading: const CloseButton(),
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            children: [
              const Spacer(),
              Semantics(
                button: true,
                label: status,
                child: GestureDetector(
                  key: const Key('orb'),
                  onTap: _tapOrb,
                  child: SizedBox.square(
                    dimension: 200,
                    child: Orb(color: _color, level: _level),
                  ),
                ),
              ),
              const SizedBox(height: 24),
              Text(
                status,
                style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 20),
              ),
              const SizedBox(height: 24),
              if (_text != null)
                Text(
                  _text!,
                  key: const Key('assistant-text'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white, fontSize: 24),
                ),
              const Spacer(flex: 2),
            ],
          ),
        ),
      ),
    );
  }
}

/// The TV assistant's orb (Assistant.kt's OrbView): a slowly turning sweep of
/// [color] and its neighbours, breathing, swelling with [level] as the person
/// speaks, in a soft glow.
class Orb extends StatefulWidget {
  const Orb({super.key, required this.color, required this.level});

  final Color color;
  final ValueNotifier<double> level;

  @override
  State<Orb> createState() => _OrbState();
}

class _OrbState extends State<Orb> with TickerProviderStateMixin {
  late final _spin = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 6),
  )..repeat();
  late final _breathe = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 800),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _spin.dispose();
    _breathe.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _OrbPainter(
      _stops(widget.color),
      _spin,
      _breathe,
      widget.level,
      Listenable.merge([_spin, _breathe, widget.level]),
    ),
  );

  static List<Color> _stops(Color accent) {
    final hsv = HSVColor.fromColor(accent);
    Color at(double dh, double s, double v) =>
        HSVColor.fromAHSV(1, (hsv.hue + dh + 360) % 360, s, v).toColor();
    return [at(-36, .9, .95), accent, at(42, .85, 1), at(80, .8, .95)];
  }
}

class _OrbPainter extends CustomPainter {
  _OrbPainter(this.stops, this.spin, this.breathe, this.level, Listenable all)
    : super(repaint: all);

  final List<Color> stops;
  final Animation<double> spin;
  final Animation<double> breathe;
  final ValueNotifier<double> level;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final maxR = size.shortestSide / 2;
    final r = maxR * (0.52 + breathe.value * 0.04 + level.value * 0.22);
    final glow = stops[1];
    canvas.drawCircle(
      c,
      maxR,
      Paint()
        ..shader = RadialGradient(
          colors: [glow.withValues(alpha: .55), glow.withValues(alpha: 0)],
          stops: [r / maxR * 0.7, 1],
        ).createShader(Rect.fromCircle(center: c, radius: maxR)),
    );
    canvas.drawCircle(
      c,
      r,
      Paint()
        ..shader = SweepGradient(
          colors: [...stops, stops[0]],
          transform: GradientRotation(spin.value * 2 * pi),
        ).createShader(Rect.fromCircle(center: c, radius: r)),
    );
  }

  @override
  bool shouldRepaint(_OrbPainter old) => old.stops != stops;
}

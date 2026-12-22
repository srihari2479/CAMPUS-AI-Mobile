import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:speech_to_text/speech_to_text.dart';
import '../services/api_service.dart';
import '../services/auth_service.dart';

enum VoiceState { idle, listening, thinking, speaking }

class _Turn {
  _Turn(this.question);
  final String question;
  String text = '';
  List<Map<String, dynamic>> blocks = [];
  bool done = false;
}

const _bg = Color(0xFF07090F);
const _surface = Color(0xFF111521);
const _line = Color(0xFF1E2433);
const _cyan = Color(0xFF22D3EE);
const _mint = Color(0xFF34D399);
const _amber = Color(0xFFF59E0B);
const _rose = Color(0xFFFB7185);

/// Voice assistant. Speech-to-text and text-to-speech run on the phone; personal questions
/// (attendance, marks, timetable, fees) are answered from records and shown as cards you can scroll back through.
class VoiceScreen extends StatefulWidget {
  const VoiceScreen({super.key});
  @override
  State<VoiceScreen> createState() => _VoiceScreenState();
}

class _VoiceScreenState extends State<VoiceScreen> with SingleTickerProviderStateMixin {
  final SpeechToText _stt = SpeechToText();
  final FlutterTts _tts = FlutterTts();
  final ScrollController _scroll = ScrollController();
  late final AnimationController _anim = AnimationController(vsync: this, duration: const Duration(seconds: 4))..repeat();

  // These notifiers drive only the small widgets that use them, so the page itself is not rebuilt per frame.
  final ValueNotifier<VoiceState> _state = ValueNotifier(VoiceState.idle);
  final ValueNotifier<double> _level = ValueNotifier(0);
  final ValueNotifier<String> _heard = ValueNotifier('');
  final List<_Turn> _turns = [];

  bool _ready = false;
  bool _telugu = false;
  bool _teluguAvailable = true;
  bool _handsFree = true;
  bool _asked = false;
  String? _error;
  Timer? _finalizer;
  List<String> _suggest = [];

  @override
  void initState() {
    super.initState();
    ApiService.warmUp();
    // Voice is for staff accounts only; anyone else is sent straight back.
    AuthService.getUserSession().then((u) {
      if (u?['is_staff'] != true && mounted) {
        Navigator.of(context).pop();
      } else {
        _init();
      }
    });
  }

  Future<void> _init() async {
    _ready = await _stt.initialize(onStatus: _onStatus, onError: _onError);
    if (_ready) {
      final locales = await _stt.locales();
      _teluguAvailable = locales.any((l) => l.localeId.toLowerCase().startsWith('te'));
    }
    await _tts.setSpeechRate(0.5);
    await _tts.awaitSpeakCompletion(false);
    _tts.setCompletionHandler(_onSpeechDone);
    _tts.setCancelHandler(() {});
    if (!_ready) _error = 'Allow the microphone permission, then reopen this screen.';
    if (mounted) setState(() {});
    if (_ready) _listen();
  }

  void _onSpeechDone() {
    if (!mounted) return;
    _state.value = VoiceState.idle;
    // Wait a beat so the microphone does not pick up the tail of our own voice.
    if (_handsFree) {
      Future.delayed(const Duration(milliseconds: 700), () {
        if (mounted && _state.value == VoiceState.idle) _listen();
      });
    }
  }

  void _onStatus(String s) {
    // Some engines only report the end of listening; give the final words a moment to arrive.
    if ((s == 'done' || s == 'notListening') && _state.value == VoiceState.listening) {
      _finalizer?.cancel();
      _finalizer = Timer(const Duration(milliseconds: 450), _finish);
    }
  }

  void _onError(dynamic e) {
    if (!mounted || _state.value != VoiceState.listening) return;
    final msg = (e.errorMsg ?? '').toString();
    if (msg == 'error_no_match' || msg == 'error_speech_timeout') {
      _state.value = VoiceState.idle;
      setState(() => _error = _heard.value.isEmpty ? "Didn't catch that — tap the orb and try again." : null);
      if (_heard.value.isNotEmpty) _finish();
      return;
    }
    _state.value = VoiceState.idle;
    setState(() => _error = msg == 'error_permission' ? 'Microphone permission is off. Enable it in phone settings.' : 'Speech recognition stopped ($msg). Tap the orb to retry.');
  }

  Future<void> _listen() async {
    if (!_ready || _state.value == VoiceState.listening || _state.value == VoiceState.thinking) return;
    await _tts.stop(); // talking over the assistant cuts it off
    HapticFeedback.selectionClick();
    _asked = false;
    _heard.value = '';
    _level.value = 0;
    _state.value = VoiceState.listening;
    if (_error != null) setState(() => _error = null);
    await _stt.listen(
      onResult: (r) {
        _heard.value = r.recognizedWords;
        if (r.finalResult) _finish();
      },
      onSoundLevelChange: (l) => _level.value = (_level.value * .6 + ((l + 2) / 12).clamp(0.0, 1.0) * .4),
      listenOptions: SpeechListenOptions(
        partialResults: true,
        cancelOnError: false,
        localeId: _telugu ? 'te_IN' : 'en_IN',
        listenFor: const Duration(seconds: 30),
        pauseFor: const Duration(milliseconds: 1600),
      ),
    );
  }

  void _finish() {
    if (_asked || !mounted) return;
    final q = _heard.value.trim();
    if (q.isEmpty) {
      if (_state.value == VoiceState.listening) _state.value = VoiceState.idle;
      return;
    }
    _asked = true;
    _ask(q);
  }

  Future<void> _ask(String q) async {
    _state.value = VoiceState.thinking;
    HapticFeedback.lightImpact();
    final turn = _Turn(q);
    setState(() => _turns.add(turn));
    _scrollToEnd();
    try {
      final res = await ApiService.adminAssistant(q);
      turn
        ..text = (res['answer'] ?? '').toString()
        ..blocks = ((res['blocks'] as List?) ?? []).cast<Map>().map((e) => e.cast<String, dynamic>()).toList();
      _suggest = ((res['suggestions'] as List?) ?? []).map((e) => e.toString()).toList();
    } catch (e) {
      turn.text = e.toString().replaceFirst('Exception: ', '');
    }
    turn.done = true;
    if (!mounted) return;
    setState(() {});
    _scrollToEnd();
    _state.value = VoiceState.speaking;
    await _tts.setLanguage(_telugu ? 'te-IN' : 'en-IN');
    await _tts.speak(_speakable(turn.text));
  }

  void _askTapped(String q) {
    if (_state.value == VoiceState.thinking) return;
    _tts.stop();
    _heard.value = q;
    _asked = true;
    _ask(q);
  }

  void _scrollToEnd() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.animateTo(_scroll.position.maxScrollExtent + 200, duration: const Duration(milliseconds: 350), curve: Curves.easeOutCubic);
      });

  String _speakable(String md) {
    var t = md
        .replaceAll(RegExp(r'\[(.*?)\]\(.*?\)'), r'$1')
        .replaceAll(RegExp(r'[*_`#>|]'), '')
        .replaceAll(RegExp(r'^\s*[-•]\s*', multiLine: true), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (t.length > 380) {
      final cut = t.lastIndexOf('. ', 380);
      t = t.substring(0, cut > 100 ? cut + 1 : 380);
    }
    return t;
  }

  Future<void> _tapOrb() async {
    switch (_state.value) {
      case VoiceState.listening:
        _finalizer?.cancel();
        await _stt.stop();
        _finalizer = Timer(const Duration(milliseconds: 350), _finish);
      case VoiceState.speaking:
        await _tts.stop();
        _state.value = VoiceState.idle;
        _listen();
      case VoiceState.thinking:
        break;
      case VoiceState.idle:
        _listen();
    }
  }

  @override
  void dispose() {
    _finalizer?.cancel();
    _anim.dispose();
    _stt.cancel();
    _tts.stop();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hasTurns = _turns.isNotEmpty;
    return Scaffold(
      backgroundColor: _bg,
      body: SafeArea(
        child: Column(
          children: [
            _topBar(),
            // The orb shrinks smoothly once there is something to read.
            AnimatedContainer(
              duration: const Duration(milliseconds: 450),
              curve: Curves.easeInOutCubic,
              height: hasTurns ? 150 : 300,
              child: Center(
                child: GestureDetector(
                  onTap: _tapOrb,
                  child: RepaintBoundary(
                    child: AnimatedScale(
                      scale: hasTurns ? .56 : 1,
                      duration: const Duration(milliseconds: 450),
                      curve: Curves.easeInOutCubic,
                      child: CustomPaint(
                        size: const Size(280, 280),
                        painter: _OrbPainter(_anim, _state, _level),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            ValueListenableBuilder<VoiceState>(
              valueListenable: _state,
              builder: (context, st, child) => AnimatedSwitcher(
                duration: const Duration(milliseconds: 220),
                child: Text(
                  switch (st) {
                    VoiceState.idle => _ready ? 'Tap the orb to talk' : 'Getting ready…',
                    VoiceState.listening => 'Listening…',
                    VoiceState.thinking => 'Looking it up…',
                    VoiceState.speaking => 'Speaking — tap to interrupt',
                  },
                  key: ValueKey(st),
                  style: TextStyle(color: _stateColor(st), fontSize: 14, fontWeight: FontWeight.w700, letterSpacing: .4),
                ),
              ),
            ),
            ValueListenableBuilder<String>(
              valueListenable: _heard,
              builder: (context, h, child) => AnimatedSize(
                duration: const Duration(milliseconds: 250),
                curve: Curves.easeOut,
                child: (h.isEmpty || _state.value != VoiceState.listening)
                    ? const SizedBox(width: double.infinity)
                    : Padding(
                        padding: const EdgeInsets.fromLTRB(28, 12, 28, 0),
                        child: Text('“$h”', textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w600, height: 1.3)),
                      ),
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(28, 12, 28, 0),
                child: Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: _rose, fontSize: 13.5)),
              ),
            const SizedBox(height: 8),
            Expanded(child: hasTurns ? _results() : _suggestions()),
          ],
        ),
      ),
    );
  }

  Color _stateColor(VoiceState s) => switch (s) {
        VoiceState.idle => const Color(0xFF8B93A7),
        VoiceState.listening => _cyan,
        VoiceState.thinking => _amber,
        VoiceState.speaking => _mint,
      };

  Widget _topBar() => Padding(
        padding: const EdgeInsets.fromLTRB(4, 4, 8, 0),
        child: Row(
          children: [
            IconButton(icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Colors.white, size: 30), onPressed: () => Navigator.of(context).pop()),
            const Text('CiteCampus Voice', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700)),
            const Spacer(),
            _pill(_telugu ? 'తెలుగు' : 'English', () {
              if (!_telugu && !_teluguAvailable) {
                setState(() => _error = 'Telugu voice input is not installed on this phone. Install it in Google app → Settings → Voice → Languages.');
                return;
              }
              setState(() {
                _telugu = !_telugu;
                _error = null;
              });
            }),
            const SizedBox(width: 6),
            _pill(_handsFree ? 'Auto-listen on' : 'Auto-listen off', () => setState(() => _handsFree = !_handsFree), on: _handsFree),
          ],
        ),
      );

  Widget _pill(String t, VoidCallback onTap, {bool on = true}) => GestureDetector(
        onTap: () {
          HapticFeedback.selectionClick();
          onTap();
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(20), border: Border.all(color: on ? _cyan.withValues(alpha: .5) : _line)),
          child: Text(t, style: TextStyle(color: on ? _cyan : Colors.white54, fontSize: 12, fontWeight: FontWeight.w700)),
        ),
      );

  Widget _suggestions() {
    const items = [
      ('Complete report of a student', Icons.person_search_rounded),
      ('Low attendance students', Icons.fact_check_outlined),
      ('Fee dues', Icons.account_balance_wallet_outlined),
      ('Latest events', Icons.event_rounded),
      ('How many students are there?', Icons.groups_rounded),
    ];
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 6, 20, 20),
      children: [
        const Padding(padding: EdgeInsets.only(bottom: 10, left: 4), child: Text('ASK ANYTHING — OR TAP ONE', style: TextStyle(color: Colors.white38, fontSize: 11, letterSpacing: 1.4, fontWeight: FontWeight.w700))),
        for (final (q, icon) in items)
          GestureDetector(
            onTap: () {
              if (q.startsWith('Complete report')) {
                setState(() => _error = 'Say it with a name, e.g. "Complete report of Srihari" or a roll number.');
                return;
              }
              _heard.value = q;
              _asked = true;
              _ask(q);
            },
            child: Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
              decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(14), border: Border.all(color: _line)),
              child: Row(children: [Icon(icon, color: _cyan, size: 19), const SizedBox(width: 12), Expanded(child: Text(q, style: const TextStyle(color: Colors.white, fontSize: 14.5)))]),
            ),
          ),
      ],
    );
  }

  Widget _results() => ListView.builder(
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
        itemCount: _turns.length + 1,
        itemBuilder: (_, i) => i < _turns.length
            ? _TurnView(turn: _turns[i], onAsk: _askTapped)
            : Wrap(spacing: 8, runSpacing: 8, children: [for (final q in _suggest) ActionChip(label: Text(q), onPressed: () => _askTapped(q), backgroundColor: _surface, labelStyle: const TextStyle(color: _cyan, fontSize: 12.5), side: const BorderSide(color: _line))]),
      );
}

class _TurnView extends StatelessWidget {
  const _TurnView({required this.turn, required this.onAsk});
  final _Turn turn;
  final void Function(String) onAsk;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 380),
      curve: Curves.easeOutCubic,
      builder: (context, v, child) => Opacity(opacity: v, child: Transform.translate(offset: Offset(0, 14 * (1 - v)), child: child)),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Align(
              alignment: Alignment.centerRight,
              child: Container(
                constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * .8),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(color: const Color(0xFF16324A), borderRadius: BorderRadius.circular(16)),
                child: Text(turn.question, style: const TextStyle(color: Colors.white, fontSize: 14.5)),
              ),
            ),
            const SizedBox(height: 10),
            if (!turn.done)
              const _Typing()
            else ...[
              if (turn.blocks.isEmpty || turn.blocks.first['type'] != 'profile') _text(turn.text),
              for (final b in turn.blocks) _block(b),
            ],
          ],
        ),
      ),
    );
  }

  Widget _text(String t) => Container(
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(16), border: Border.all(color: _line)),
        child: Text(t, style: const TextStyle(color: Colors.white, fontSize: 14, height: 1.5)),
      );

  Color _tone(dynamic t) => switch (t) { 'good' => _mint, 'warn' => _amber, 'bad' => _rose, _ => Colors.white };

  Widget _block(Map<String, dynamic> b) {
    switch (b['type']) {
      case 'profile':
        return _card(
          child: Row(children: [
            CircleAvatar(radius: 24, backgroundColor: _cyan.withValues(alpha: .15), child: Text('${b['name']}'.substring(0, 1), style: const TextStyle(color: _cyan, fontWeight: FontWeight.w800, fontSize: 20))),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${b['name']}', style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w800)),
                Text('${b['roll_no']} · ${b['sub']}', style: const TextStyle(color: Colors.white54, fontSize: 12.5)),
              ]),
            ),
          ]),
        );
      case 'stats':
        final items = (b['items'] as List).cast<Map>();
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(children: [
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) const SizedBox(width: 8),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 10),
                  decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(14), border: Border.all(color: _line)),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    FittedBox(fit: BoxFit.scaleDown, child: Text('${items[i]['value']}', style: TextStyle(color: _tone(items[i]['tone']), fontSize: 22, fontWeight: FontWeight.w800))),
                    const SizedBox(height: 2),
                    Text('${items[i]['label']}', style: const TextStyle(color: Colors.white54, fontSize: 11.5)),
                  ]),
                ),
              ),
            ],
          ]),
        );
      case 'insights':
        return _card(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${b['title']}', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            for (final i in (b['items'] as List).cast<Map>())
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Padding(padding: const EdgeInsets.only(top: 5), child: Icon(Icons.circle, size: 8, color: _tone(i['tone']))),
                  const SizedBox(width: 10),
                  Expanded(child: Text('${i['text']}', style: const TextStyle(color: Colors.white70, fontSize: 13.5, height: 1.35))),
                ]),
              ),
          ]),
        );
      case 'bars':
        return _card(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${b['title']}', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
            const SizedBox(height: 10),
            for (final i in (b['items'] as List).cast<Map>())
              Padding(
                padding: const EdgeInsets.only(bottom: 9),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Expanded(child: Text('${i['label']}', style: const TextStyle(color: Colors.white70, fontSize: 12.5))),
                    Text('${i['value']}${i['suffix'] ?? ''}', style: TextStyle(color: i['tone'] == null ? Colors.white : _tone(i['tone']), fontWeight: FontWeight.w700, fontSize: 12.5)),
                  ]),
                  const SizedBox(height: 4),
                  _bar(_n(i['value']) / (_n(i['max']) == 0 ? 1 : _n(i['max'])), i['tone'] == null ? _cyan : _tone(i['tone'])),
                ]),
              ),
          ]),
        );
      case 'table':
        final cols = (b['columns'] as List).map((e) => '$e').toList();
        final rows = (b['rows'] as List).map((r) => (r as List).map((e) => '$e').toList()).toList();
        final link = b['link_col'] as int?;
        return _card(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('${b['title']}', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Table(
                defaultColumnWidth: const IntrinsicColumnWidth(),
                border: const TableBorder(horizontalInside: BorderSide(color: _line)),
                children: [
                  TableRow(children: [for (final c in cols) Padding(padding: const EdgeInsets.fromLTRB(0, 4, 18, 8), child: Text(c, style: const TextStyle(color: Colors.white38, fontSize: 11.5, fontWeight: FontWeight.w700)))]),
                  for (final r in rows)
                    TableRow(children: [
                      for (var c = 0; c < r.length; c++)
                        GestureDetector(
                          onTap: link == c ? () => onAsk('Complete report of ${r[c]}') : null,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(0, 9, 18, 9),
                            child: Text(r[c], style: TextStyle(color: link == c ? _cyan : Colors.white, fontSize: 13, decoration: link == c ? TextDecoration.underline : null, decorationColor: _cyan)),
                          ),
                        ),
                    ]),
                ],
              ),
            ),
          ]),
        );
      default:
        return const SizedBox.shrink();
    }
  }
}

class _Typing extends StatelessWidget {
  const _Typing();
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(16), border: Border.all(color: _line)),
        child: const SizedBox(width: 44, height: 8, child: LinearProgressIndicator(minHeight: 3, color: _cyan, backgroundColor: _line)),
      );
}

Widget _card({required Widget child}) => Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: _surface, borderRadius: BorderRadius.circular(16), border: Border.all(color: _line)),
      child: child,
    );

Widget _bar(double frac, Color c) => ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: frac.clamp(0.0, 1.0)),
        duration: const Duration(milliseconds: 700),
        curve: Curves.easeOutCubic,
        builder: (context, v, child) => LinearProgressIndicator(value: v, minHeight: 7, color: c, backgroundColor: _line),
      ),
    );

num _n(dynamic v) => v is num ? v : num.tryParse('$v') ?? 0;

/// Paints the orb from the animation clock and notifiers directly, so frames never rebuild widgets.
class _OrbPainter extends CustomPainter {
  _OrbPainter(this.clock, this.state, this.level) : super(repaint: Listenable.merge([clock, state, level]));
  final Animation<double> clock;
  final ValueNotifier<VoiceState> state;
  final ValueNotifier<double> level;

  double _energy = .05;
  Color _color = const Color(0xFF8B93A7);

  static Color _target(VoiceState s) => switch (s) {
        VoiceState.idle => const Color(0xFF8B93A7),
        VoiceState.listening => _cyan,
        VoiceState.thinking => _amber,
        VoiceState.speaking => _mint,
      };

  @override
  void paint(Canvas canvas, Size size) {
    final t = clock.value * 2 * math.pi * 4; // the controller loops every 4 s
    final st = state.value;
    final c = size.center(Offset.zero);
    final base = size.width * .27;
    final targetE = switch (st) {
      VoiceState.listening => .10 + level.value * .65,
      VoiceState.speaking => .32 + .12 * math.sin(t * 3),
      VoiceState.thinking => .12,
      VoiceState.idle => .05 + .02 * math.sin(t),
    };
    _energy += (targetE - _energy) * .18; // ease toward the target for smooth transitions
    _color = Color.lerp(_color, _target(st), .12)!;

    // Soft halo
    canvas.drawCircle(c, base * (2.0 + _energy), Paint()..shader = RadialGradient(colors: [_color.withValues(alpha: .20), _color.withValues(alpha: 0)]).createShader(Rect.fromCircle(center: c, radius: base * (2.0 + _energy))));

    // Wobbling blob: radius varies smoothly around the circle
    final path = Path();
    const n = 90;
    for (var i = 0; i <= n; i++) {
      final a = i / n * 2 * math.pi;
      final wob = _energy * base * .55 * (math.sin(a * 3 + t) * .5 + math.sin(a * 5 - t * 1.3) * .3 + math.sin(a * 2 + t * .7) * .2);
      final r = base * (1 + _energy * .25) + wob;
      final p = Offset(c.dx + r * math.cos(a), c.dy + r * math.sin(a));
      i == 0 ? path.moveTo(p.dx, p.dy) : path.lineTo(p.dx, p.dy);
    }
    path.close();
    canvas.drawPath(
      path,
      Paint()..shader = RadialGradient(colors: [Colors.white.withValues(alpha: .92), _color, _color.withValues(alpha: .65)], stops: const [0, .45, 1], center: const Alignment(-.35, -.4)).createShader(Rect.fromCircle(center: c, radius: base * 1.5)),
    );

    if (st == VoiceState.thinking) {
      canvas.drawArc(Rect.fromCircle(center: c, radius: base + 20), t * .5, math.pi * 1.1, false, Paint()..color = Colors.white.withValues(alpha: .85)..style = PaintingStyle.stroke..strokeWidth = 3..strokeCap = StrokeCap.round);
    }
    if (st == VoiceState.listening) {
      // Live level bars
      for (var i = -3; i <= 3; i++) {
        final h = 6 + (level.value * 30 + 4) * (1 - i.abs() * .18) * (.6 + .4 * math.sin(t * 2 + i));
        canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromCenter(center: c.translate(i * 11.0, 0), width: 5, height: h), const Radius.circular(3)), Paint()..color = Colors.white.withValues(alpha: .95));
      }
    } else if (st == VoiceState.idle) {
      final p = Paint()..color = Colors.white;
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromCenter(center: c.translate(0, -5), width: 17, height: 30), const Radius.circular(9)), p);
      canvas.drawRect(Rect.fromCenter(center: c.translate(0, 19), width: 3, height: 9), p);
    }
  }

  @override
  bool shouldRepaint(_OrbPainter old) => false;
}

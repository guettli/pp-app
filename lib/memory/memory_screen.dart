// The memory games: the child remembers a few pictures (or words) for a
// moment and finds them again.
//
// "Remember the pictures" (👀, [MemoryGame.look]): a few pictures, then
// they hide (🙈, five seconds), then the child taps them among six.
//
// "Remember the words" (🧠, [MemoryGame.hear]): the phone says a few
// words, no pictures; after a short wait the child taps their pictures
// among six.
//
// "What's missing?" (❓, [MemoryGame.missing]): a few pictures, they
// hide, they come back with a gap; the child taps the one that is gone
// among three.
//
// "What did you see?" (👀🎤, [MemoryGame.say]): a few pictures, they
// hide, then the child names them, one after the other; each named one
// comes back in its place. The microphone opens by itself after each
// word; when nothing was heard, the child taps 🎤.
//
// A right tap (or word) says the word; a wrong one too, with a low sound.
// After two wrong ones the right pictures are shown and the round goes
// on. Only a question solved without a wrong one counts for the stars.
// Only "What did you see?" uses the microphone.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../data/phrases.dart';
import '../game/feedback.dart';
import '../game/game_io.dart';
import '../game/rocket_launch.dart';
import '../game/voice_effects.dart';
import '../quiz/quiz_lines.dart';
import '../quiz/quiz_rules.dart' show heardOption, quizStars, soundsSimilar;
import '../quiz/word_listener.dart';
import '../ui/emoji_image.dart';
import '../ui/intros.dart';
import '../ui/round_button.dart';
import '../ui/round_parts.dart';
import '../ui/strings.dart';
import 'memory_rules.dart';

enum _Phase {
  /// The intro or the short cue before a question.
  speaking,

  /// The pictures are there to look at.
  show,

  /// The words are being said.
  hearing,

  /// Nothing to see: remember!
  hide,

  /// Tap the pictures (or, "What did you see?", name them: see [_Mic]).
  pick,

  /// The question is done.
  result,
}

/// "What did you see?" while naming: what the microphone does.
enum _Mic { busy, ready, listening, thinking }

class MemoryScreen extends StatefulWidget {
  const MemoryScreen({
    super.key,
    required this.app,
    required this.game,
    this.round,
    this.intro = true,
  });

  final AppState app;
  final MemoryGame game;

  /// The questions; a new random round if null (tests set it).
  final List<MemoryQuestion>? round;

  /// Say what to do before the first question (off in tests of the flow).
  final bool intro;

  /// How long the pictures hide (and after the words, how long to wait).
  static const hideSeconds = 5;

  /// How long [n] pictures are shown.
  static Duration showTime(int n) => Duration(milliseconds: 1500 + 1000 * n);

  /// Wrong taps (or words) before the right pictures are shown.
  static const maxWrong = 2;

  /// "What did you see?": words not understood in a row before the
  /// microphone waits for a tap.
  static const maxUnclear = 2;

  /// The key of the best round in [Progress.thinkBest].
  static String progressKey(MemoryGame game) => 'memory-${game.name}';

  @override
  State<MemoryScreen> createState() => _MemoryScreenState();
}

class _MemoryScreenState extends State<MemoryScreen>
    with WidgetsBindingObserver {
  late final Speaker _tts;
  late final SoundOut _sfx;
  late final math.Random _rng;
  late final MemoryLines _lines = MemoryLines.of(_lang);
  late final List<MemoryQuestion> _round = widget.round ?? _makeRound();

  _Phase _phase = _Phase.speaking;
  int _index = 0;

  /// Per question: solved without a wrong tap (true), not (false), not yet.
  late final List<bool?> _results = List.filled(_round.length, null);

  /// Pictures of the current question tapped rightly / wrongly.
  final _found = <Phrase>{};
  final _wrong = <Phrase>{};

  /// "Remember the words": how many words were said (or are being).
  int _heard = 0;

  /// Seconds left while the pictures hide.
  int _hideLeft = 0;

  /// "What did you see?": the microphone, and the words not understood in
  /// a row.
  _Mic _mic = _Mic.busy;
  int _unclear = 0;

  /// Tries of the current question in which the mic heard nothing.
  int _silent = 0;

  /// The child tapped 🎤 to stop this listening: a silence then waits
  /// for the next tap instead of listening again by itself.
  bool _tapped = false;

  /// Words heard for the current question (understood or not): enough,
  /// and the pictures are shown (a child saying the same wrong word
  /// again and again, or one the phone does not understand).
  int _tries = 0;
  int get _maxTries => _q.shown.length + 3;
  WordListener? _listenerOrNull;
  WordListener get _listener =>
      _listenerOrNull ??= WordListener(widget.app.io.mic());

  late bool _introDone = !widget.intro;
  String? _lastPraise;

  /// Incremented to stop what runs (new question, pause, closing).
  int _flow = 0;
  bool _paused = false;
  bool _over = false;
  Timer? _onward;
  Timer? _donePraise;

  String get _lang => widget.app.book.lang;
  MemoryQuestion get _q => _round[_index];
  bool get _hear => widget.game == MemoryGame.hear;
  bool get _missing => widget.game == MemoryGame.missing;
  bool get _naming => widget.game == MemoryGame.say;

  bool _harderSaid = false;

  /// Three stars before: a picture more per question.
  late final bool _harder =
      widget.round == null &&
      widget.app.progress.thinkBest(
            MemoryScreen.progressKey(widget.game),
            _lang,
          ) >=
          3;

  String get _which => switch (widget.game) {
    MemoryGame.look => _lines.whichSeen,
    MemoryGame.hear => _lines.whichHeard,
    MemoryGame.missing => _lines.whichMissing,
    MemoryGame.say => _lines.whichSay,
  };

  List<MemoryQuestion> _makeRound() {
    final app = widget.app;
    // "Remember the words": no wrong picture that sounds like a word said
    bool similar(Phrase a, Phrase b) =>
        soundsSimilar(app.comparer, app.book.lang, a, b);
    // what did you see: each picture's word must be understood among the
    // words listened for (the shown ones and some that were not there)
    bool fair(List<Phrase> shown, List<Phrase> options) => shown.every(
      (p) => heardOption(app.comparer, options, p.ipa, app.book.lang) == p,
    );
    List<MemoryQuestion> make(List<Phrase> pool) => makeMemoryRound(
      widget.game,
      pool,
      _rng,
      // what did you see: the recogniser must tell the words apart
      similar: _hear || _naming ? similar : null,
      fair: _naming ? fair : null,
      harder: _harder,
    );
    final round = make(app.knownWords());
    if (round.length == memoryRoundSizes(widget.game, harder: _harder).length) {
      return round;
    }
    return make(app.book.phrases);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final io = widget.app.io;
    _tts = io.speaker();
    _sfx = io.soundPlayer();
    _rng = io.random();
    _tts.setLanguage(_lang);
    WidgetsBinding.instance.addPostFrameCallback((_) => _ask());
  }

  @override
  void dispose() {
    _flow++;
    WidgetsBinding.instance.removeObserver(this);
    _onward?.cancel();
    _donePraise?.cancel();
    _listenerOrNull?.dispose();
    _quietly(_tts.stop);
    _quietly(_sfx.dispose);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _paused = true;
      _flow++;
      _onward?.cancel();
      _donePraise?.cancel();
      _listenerOrNull?.cancel(); // the mic first
      _quietly(_tts.stop);
      _quietly(_sfx.stop);
    } else if (state == AppLifecycleState.resumed) {
      if (!_paused) return;
      _paused = false;
      if (_over || !mounted) return;
      switch (_phase) {
        // cut off while looking or remembering: the question once more
        case _Phase.speaking || _Phase.show || _Phase.hearing || _Phase.hide:
          _ask();
        // naming: the mic waits for a tap (it must not open by itself)
        case _Phase.pick when _naming:
          setState(() => _mic = _Mic.ready);
        case _Phase.pick:
          _repeat();
        case _Phase.result:
          _onward = Timer(const Duration(milliseconds: 900), _next);
      }
    }
  }

  bool _current(int id) => mounted && id == _flow && !_paused;

  Future<void> _say(String text) async {
    try {
      await _tts.stop();
      await _tts
          .speak(text)
          .timeout(Duration(seconds: 3 + text.length ~/ 4), onTimeout: () {});
    } catch (e, st) {
      debugPrint('tts failed: $e\n$st');
    }
  }

  static Future<void> _quietly(Future<void> Function() f) async {
    try {
      await f();
    } catch (e, st) {
      debugPrint('sound failed: $e\n$st');
    }
  }

  Future<void> _sound(Float32List s) async {
    if (_paused) return;
    await _quietly(() async {
      await _sfx.stop();
      await _sfx.play(wavBytes(s));
    });
  }

  Future<bool> _wait(int id, Duration d) async {
    await Future<void>.delayed(d);
    return _current(id);
  }

  /// The current question from the start: (intro or cue,) show or say,
  /// hide, then the pictures to tap.
  Future<void> _ask() async {
    if (_over || !mounted || _round.isEmpty) return;
    final id = ++_flow;
    _onward?.cancel();
    setState(() {
      _phase = _Phase.speaking;
      _found.clear();
      _wrong.clear();
      _heard = 0;
      _mic = _Mic.busy;
      _unclear = 0;
      _silent = 0;
      _tries = 0;
    });
    if (!_introDone) {
      _introDone = true;
      await _say(
        introLine(switch (widget.game) {
          MemoryGame.look => GameIntro.memoryLook,
          MemoryGame.hear => GameIntro.memoryHear,
          MemoryGame.missing => GameIntro.memoryMissing,
          MemoryGame.say => GameIntro.memorySay,
        }, _lang),
      );
    } else {
      await _say(_hear ? _lines.listen : _lines.look);
    }
    // once: the child did well, now there are more
    if (_harder && !_harderSaid && _current(id)) {
      await _say(_lines.harder);
      // cut off (paused): said again when the question starts again
      _harderSaid = _current(id);
    }
    if (!await _wait(id, const Duration(milliseconds: 300))) return;
    if (_hear) {
      setState(() => _phase = _Phase.hearing);
      for (final (i, p) in _q.shown.indexed) {
        setState(() => _heard = i + 1);
        await _say(p.text);
        if (!await _wait(id, const Duration(milliseconds: 700))) return;
      }
    } else {
      setState(() => _phase = _Phase.show);
      if (!await _wait(id, MemoryScreen.showTime(_q.shown.length))) return;
    }
    for (var left = MemoryScreen.hideSeconds; left > 0; left--) {
      setState(() {
        _phase = _Phase.hide;
        _hideLeft = left;
      });
      if (!await _wait(id, const Duration(seconds: 1))) return;
    }
    setState(() => _phase = _Phase.pick);
    await _say(_which);
    if (_naming && _current(id)) await _listen(id);
  }

  /// 🔊: the question once more (only while tapping, or while the mic
  /// waits for a tap).
  Future<void> _repeat() async {
    if (_phase != _Phase.pick || _over) return;
    if (_naming && _mic != _Mic.ready) return;
    ++_flow;
    await _say(_which);
  }

  /// 🎤: listening -> done; waiting -> listen now.
  void _onMic() {
    if (_phase != _Phase.pick || _over) return;
    switch (_mic) {
      case _Mic.listening:
        _tapped = true;
        _listener.stopNow();
      case _Mic.ready:
        _listen(++_flow);
      case _Mic.busy || _Mic.thinking:
        break;
    }
  }

  /// The mic could not listen, or heard nothing: wait for 🎤.
  void _micWaits(int id, String Function(S) message) {
    if (!mounted || id != _flow) return;
    setState(() => _mic = _Mic.ready);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message(S.of(context)))));
  }

  /// "What did you see?": one word from the child, then what it was.
  Future<void> _listen(int id) async {
    setState(() => _mic = _Mic.busy);
    bool allowed;
    try {
      allowed = await _listener.mic.hasPermission();
    } catch (e, st) {
      debugPrint('permission check failed: $e\n$st');
      allowed = false;
    }
    if (!_current(id)) return;
    if (!allowed) {
      _micWaits(id, (s) => s.needMic);
      return;
    }
    // let the speaker's echo fade before the mic opens
    if (!await _wait(id, const Duration(milliseconds: 250))) return;
    await _quietly(_tts.stop);
    await _quietly(_sfx.stop);
    if (!_current(id)) return;
    _tapped = false;
    setState(() => _mic = _Mic.listening);
    final heard = await _listener.listen(
      onChunk: () {
        if (mounted) setState(() {});
      },
    );
    if (!_current(id)) return;
    if (heard == null) {
      _micWaits(id, (s) => s.tryAgain);
      return;
    }
    if (!heard.speech) {
      // said, not only written: the child may not read the message; the
      // first time the phone listens again by itself
      final again = _silent++ == 0 && !_tapped;
      setState(() => _mic = _Mic.busy);
      await _say(notHeardLine(_lang, again: again));
      if (!_current(id)) return;
      if (again) {
        await _listen(id);
        return;
      }
      _micWaits(id, (s) => s.notHeardVoice);
      return;
    }
    _silent = 0; // "twice": in a row
    setState(() => _mic = _Mic.thinking);
    Phrase? said;
    try {
      final rec = await widget.app.recognizer
          .recognize(heard.audio)
          .timeout(const Duration(seconds: 20));
      said = heardOption(widget.app.comparer, _q.options, rec.ipa, _lang);
      debugPrint('memory: heard "${rec.ipa}" -> ${said?.text}');
    } catch (e, st) {
      debugPrint('recognition failed: $e\n$st');
      _micWaits(id, (s) => s.tryAgain);
      return;
    }
    if (!_current(id)) return;
    setState(() => _mic = _Mic.busy);
    await _named(id, said);
  }

  /// [said]: the word the child said (one of the question's words), or
  /// null when it was not understood.
  Future<void> _named(int id, Phrase? said) async {
    // every word counts: never stuck on a word the phone cannot understand
    _tries++;
    if (said == null) {
      _unclear++;
      if (_tries >= _maxTries) {
        await _done(id, null);
        return;
      }
      await _say(QuizLines.of(_lang).notUnderstood);
      if (!_current(id)) return;
      if (_unclear >= MemoryScreen.maxUnclear) {
        setState(() => _mic = _Mic.ready);
        return;
      }
      await _listen(id);
      return;
    }
    _unclear = 0;
    if (_q.shown.contains(said)) {
      setState(() => _found.add(said));
      if (_found.length == _q.shown.length) {
        await _done(id, said);
        return;
      }
      unawaited(_sound(jingle(2, _rng)));
      await _say('${said.text}! ${_lines.more}');
    } else {
      setState(() => _wrong.add(said));
      unawaited(_sound(jingle(0, _rng)));
      if (_wrong.length >= MemoryScreen.maxWrong) {
        await _done(id, null);
        return;
      }
      if (!await _wait(id, const Duration(milliseconds: 400))) return;
      await _say(_lines.notThere);
    }
    if (!_current(id)) return;
    // the same words again and again: enough, show them
    if (_tries >= _maxTries) {
      await _done(id, null);
      return;
    }
    await _listen(id);
  }

  Future<void> _tap(Phrase p) async {
    if (_phase != _Phase.pick || _over) return;
    if (_found.contains(p) || _wrong.contains(p)) return;
    final id = ++_flow;
    final answers = _q.answers;
    if (answers.contains(p)) {
      setState(() => _found.add(p));
      if (_found.length == answers.length) {
        await _done(id, p);
        return;
      }
      unawaited(_sound(jingle(2, _rng)));
      await _say(p.text);
      return;
    }
    setState(() => _wrong.add(p));
    unawaited(_sound(jingle(0, _rng)));
    if (_wrong.length >= MemoryScreen.maxWrong) {
      await _done(id, null);
      return;
    }
    if (!await _wait(id, const Duration(milliseconds: 400))) return;
    // not just the word: why it was not right
    await _say(switch (widget.game) {
      MemoryGame.hear => '${p.text}? ${_lines.notSaid}',
      // still there, or never shown at all
      MemoryGame.missing when _q.shown.contains(p) =>
        '${p.text}? ${_lines.notGone}',
      _ => '${p.text}? ${_lines.notThere}',
    });
  }

  /// The question is over: [last] the tap that found the last picture, or
  /// null when the child gave up after too many wrong taps.
  Future<void> _done(int id, Phrase? last) async {
    final first = _wrong.isEmpty;
    setState(() {
      _phase = _Phase.result;
      _results[_index] = last != null && first;
    });
    if (last != null) {
      unawaited(_sound(jingle(first ? 3 : 2, _rng)));
    }
    if (!await _wait(id, const Duration(milliseconds: 500))) return;
    if (last != null) {
      // right after a wrong tap: still right, a "well done" (not "almost")
      final praise = pickPraise(_lang, first ? 3 : 2, _rng, avoid: _lastPraise);
      _lastPraise = praise;
      await _say('${last.text}! $praise');
    } else {
      // these were the ones: their words, while they light up
      final missed = [
        for (final a in _q.answers)
          if (!_found.contains(a)) a.text,
      ];
      // all of them, in order ("Es waren: Schuh und Hut."): the ones
      // found too, the sentence stays whole
      await _say(
        widget.game == MemoryGame.missing
            ? _lines.goneWas(missed.join())
            : _lines.answersWere([for (final a in _q.answers) a.text]),
      );
    }
    if (!_current(id)) return;
    _onward = Timer(const Duration(milliseconds: 900), _next);
  }

  void _next() {
    _onward?.cancel();
    if (!mounted || _over || _phase != _Phase.result) return;
    _flow++;
    _quietly(_tts.stop);
    if (_index + 1 >= _round.length) {
      _finish();
      return;
    }
    setState(() => _index++);
    _ask();
  }

  Future<void> _finish() async {
    _over = true;
    _flow++;
    final right = _results.where((r) => r == true).length;
    final stars = quizStars(right, _round.length);
    var record = false;
    try {
      record = await widget.app.progress.recordThink(
        MemoryScreen.progressKey(widget.game),
        _lang,
        stars,
      );
    } catch (e, st) {
      debugPrint('saving the memory record failed: $e\n$st');
    }
    if (!mounted) return;
    unawaited(_sound(fanfare(_rng)));
    // the round is done: see roundEndPraise
    var text = roundEndPraise(_lang, stars, _rng, avoid: _lastPraise);
    if (record) text = '$text ${newRecordLine(_lang)}';
    _donePraise = Timer(const Duration(milliseconds: 1400), () {
      if (mounted && !_paused) _say(text);
    });
    await showRoundEnd(
      context,
      stars: stars,
      right: right,
      total: _round.length,
      record: record,
      again: (_) =>
          MemoryScreen(app: widget.app, game: widget.game, intro: false),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Scaffold(
      backgroundColor: const Color(0xFF14143A),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        title: Text(switch (widget.game) {
          MemoryGame.look => s.lookTitle,
          MemoryGame.hear => s.hearWordsTitle,
          MemoryGame.missing => s.missingTitle,
          MemoryGame.say => s.sayWhatTitle,
        }),
      ),
      body: SafeArea(
        child: Stack(
          children: [
            const Positioned.fill(child: Starfield()),
            if (_round.isEmpty)
              Center(child: Text(s.tryAgain, style: _text))
            else
              Column(
                children: [
                  ProgressDots(results: _results, index: _index),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: _stage(),
                    ),
                  ),
                  _controls(s),
                  const SizedBox(height: 24),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _stage() => switch (_phase) {
    _Phase.speaking => _big(_hear ? '👂' : '👀', key: 'memory-wait'),
    // "What's missing?": where the gap row will be, in its layout
    _Phase.show when _missing => _missingLayout(),
    _Phase.show when _naming => _gapRow(),
    _Phase.show => _grid([
      for (final (i, p) in _q.shown.indexed)
        _picture(p.emoji, key: 'memory-shown-$i'),
    ]),
    _Phase.hearing => _big(
      '👂',
      key: 'memory-hearing',
      dots: _q.shown.length,
      lit: _heard,
    ),
    _Phase.hide => _big(
      '🙈',
      key: 'memory-hide',
      dots: MemoryScreen.hideSeconds,
      lit: _hideLeft,
    ),
    _Phase.pick || _Phase.result =>
      _missing
          ? _missingLayout()
          : _naming
          ? _gapRow()
          : _options(),
  };

  /// "What's missing?": the pictures in a panel (the same place and
  /// layout when shown and when one is gone), the choices beside or below.
  Widget _missingLayout() => LayoutBuilder(
    builder: (context, c) {
      final wide = c.maxWidth > c.maxHeight;
      final picking = _phase != _Phase.show;
      return Flex(
        direction: wide ? Axis.horizontal : Axis.vertical,
        children: [
          Expanded(child: _gapRow()),
          SizedBox.square(dimension: wide ? 0 : 12),
          Expanded(child: picking ? _options() : const SizedBox()),
        ],
      );
    },
  );

  /// One big picture, with a row of dots under it ([lit] of [dots] full).
  Widget _big(String emoji, {required String key, int dots = 0, int lit = 0}) =>
      LayoutBuilder(
        builder: (context, c) {
          final size = math.max(
            40.0,
            math.min(160.0, math.min(c.maxWidth, c.maxHeight) - 60),
          );
          return Center(
            child: Column(
              key: ValueKey(key),
              mainAxisSize: MainAxisSize.min,
              children: [
                EmojiImage(emoji, size: size),
                if (dots > 0) ...[
                  const SizedBox(height: 16),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < dots; i++)
                        Container(
                          width: 20,
                          height: 20,
                          margin: const EdgeInsets.symmetric(horizontal: 6),
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: i < lit
                                ? const Color(0xFFFFD54F)
                                : Colors.white24,
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          );
        },
      );

  /// "What's missing?": the pictures again, ❓ where one is gone (after
  /// the answer, the one that was gone).
  /// The gap row sits in its own light panel: it is to look at, the
  /// pictures below are to tap.
  Widget _gapRow() => Container(
    key: const ValueKey('memory-gap-panel'),
    margin: const EdgeInsets.symmetric(horizontal: 12),
    padding: const EdgeInsets.all(8),
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(28),
    ),
    child: _grid([
      for (final (i, p) in _q.shown.indexed)
        if (_phase == _Phase.show)
          _picture(p.emoji, key: 'memory-shown-$i')
        // naming: each named picture comes back in its place
        else if (_naming)
          _found.contains(p)
              ? _picture(
                  p.emoji,
                  key: 'memory-slot-$i',
                  color: const Color(0xFF2E7D32),
                )
              : _phase == _Phase.result
              ? _picture(
                  p.emoji,
                  key: 'memory-slot-$i',
                  frame: const Color(0xFF4ADE80),
                )
              : _picture(
                  '❓',
                  key: 'memory-slot-$i',
                  color: const Color(0xFFF59E0B),
                )
        else if (p == _q.missing)
          _picture(
            _phase == _Phase.result ? p.emoji : '❓',
            key: 'memory-gap',
            color: _phase == _Phase.result
                ? const Color(0xFF2E7D32)
                : const Color(0xFFF59E0B),
          )
        else
          _picture(p.emoji, key: 'memory-left-$i'),
    ]),
  );

  Widget _options() =>
      _grid([for (final (i, o) in _q.options.indexed) _option(o, i)]);

  Widget _option(Phrase o, int i) {
    final result = _phase == _Phase.result;
    final isAnswer = _q.answers.contains(o);
    final found = _found.contains(o);
    final wrong = _wrong.contains(o);
    // after the answer: the found ones green, those not found framed
    final shown = result && isAnswer && !found;
    final color = found
        ? const Color(0xFF2E7D32)
        : wrong
        ? const Color(0xFFB45309)
        : null;
    return Opacity(
      opacity: wrong || (result && !isAnswer) ? 0.45 : 1,
      child: _picture(
        o.emoji,
        key: 'memory-option-$i',
        color: color,
        frame: shown ? const Color(0xFF4ADE80) : null,
        onTap: () => _tap(o),
      ),
    );
  }

  Widget _picture(
    String emoji, {
    required String key,
    Color? color,
    Color? frame,
    VoidCallback? onTap,
  }) => Material(
    key: ValueKey(key),
    color: color ?? const Color(0xFF2B2B6B),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(24),
      side: frame == null
          ? BorderSide.none
          : BorderSide(color: frame, width: 6),
    ),
    child: InkWell(
      borderRadius: BorderRadius.circular(24),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: FittedBox(child: EmojiImage(emoji, size: 160)),
      ),
    ),
  );

  /// [cells] as big as they fit, in rows of equal length (the last may be
  /// shorter).
  Widget _grid(List<Widget> cells) => LayoutBuilder(
    builder: (context, c) {
      const gap = 12.0;
      final n = cells.length;
      var perRow = 1;
      var cell = 0.0;
      for (var per = 1; per <= n; per++) {
        final rows = (n / per).ceil();
        final size = math.min(
          (c.maxWidth - gap * (per + 1)) / per,
          (c.maxHeight - gap * (rows - 1)) / rows,
        );
        if (size > cell) {
          cell = size;
          perRow = per;
        }
      }
      // never bigger than the room (a tiny landscape phone at large text)
      cell = math.max(math.min(cell, 220), 0);
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var r = 0; r < n; r += perRow) ...[
              if (r > 0) const SizedBox(height: gap),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = r; i < math.min(r + perRow, n); i++) ...[
                    if (i > r) const SizedBox(width: gap),
                    SizedBox.square(dimension: cell, child: cells[i]),
                  ],
                ],
              ),
            ],
          ],
        ),
      );
    },
  );

  Widget _controls(S s) {
    final result = _phase == _Phase.result;
    final canRepeat = _phase == _Phase.pick && (!_naming || _mic == _Mic.ready);
    final naming = _naming && _phase == _Phase.pick;
    final listening = naming && _mic == _Mic.listening;
    final busy = naming && (_mic == _Mic.busy || _mic == _Mic.thinking);
    final level = listening ? (_listener.level * 8).clamp(0.0, 0.3) : 0.0;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        RoundButton(
          key: const ValueKey('memory-repeat'),
          tooltip: s.listen,
          color: const Color(0xFF3B82F6),
          onTap: canRepeat ? _repeat : null,
          dimmed: !canRepeat,
          child: const EmojiImage('🔊', size: 40),
        ),
        if (_naming)
          AnimatedScale(
            scale: 1 + level,
            duration: const Duration(milliseconds: 120),
            child: RoundButton(
              key: const ValueKey('memory-mic'),
              tooltip: listening ? s.yourTurn : s.speak,
              size: 96,
              onTap: naming && !busy ? _onMic : null,
              dimmed: naming ? (busy ? false : null) : true,
              color: listening
                  ? const Color(0xFFFF5252)
                  : busy
                  ? const Color(0xFF3D5AFE)
                  : const Color(0xFFFF9100),
              child: EmojiImage(busy ? '👂' : '🎤', size: 52),
            ),
          ),
        RoundButton(
          tooltip: s.next,
          color: const Color(0xFF00C853),
          onTap: result && !_over ? _next : null,
          child: const Icon(
            Icons.arrow_forward_rounded,
            color: Colors.white,
            size: 40,
          ),
        ),
      ],
    );
  }

  static const _text = TextStyle(
    color: Colors.white,
    fontWeight: FontWeight.w800,
    shadows: [Shadow(blurRadius: 6, color: Colors.black45)],
  );
}

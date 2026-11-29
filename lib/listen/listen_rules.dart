// "Listen closely": the phone says a word, the child taps its picture
// among four. No microphone, no reading.
import 'dart:math' as math;

import '../data/phrases.dart';
import '../game/answer_slots.dart';

/// One question: the word that is said and the pictures to choose from
/// (the answer among them, in random order).
class ListenQuestion {
  const ListenQuestion(this.answer, this.options);

  final Phrase answer;
  final List<Phrase> options;

  @override
  String toString() =>
      '${answer.text}: ${options.map((o) => o.text).join(', ')}';
}

/// How alike two words sound, 0..1 (higher: easier to confuse).
typedef Closeness = double Function(Phrase a, Phrase b);

/// Whether [a] and [b] must not be options of the same question: the same
/// picture, or a word that is said the same (one accepted word of [a] is
/// also one of [b], or both sound exactly alike).
bool sameForTheEar(Phrase a, Phrase b) {
  if (a.emoji == b.emoji) return true;
  String norm(String ipa) => ipa.replaceAll(RegExp(r'[/\[\]ˈˌ.\s]'), '');
  for (final x in a.accepted) {
    for (final y in b.accepted) {
      if (x.text.toLowerCase() == y.text.toLowerCase()) return true;
      if (norm(x.ipa) == norm(y.ipa)) return true;
    }
  }
  return false;
}

/// Words this close (see [Closeness]) sound the same to a child.
const sameSound = 0.95;

/// [count] questions with [options] pictures each, answers from [pool]
/// (no answer twice). The first half gets random wrong pictures; in the
/// second half one wrong picture is the word from [pool] that sounds most
/// like the answer (Maus / Haus), so the round gets harder; only if it is
/// at least [closeEnough] alike (otherwise it is just another picture).
///
/// An earlier answer is never a wrong picture later (that confuses), and
/// the wrong pictures are the least shown ones first: no "Buch" in every
/// question, which a child soon learns is never the answer.
List<ListenQuestion> makeListenRound(
  List<Phrase> pool,
  math.Random rng, {
  required Closeness closeness,
  int count = 8,
  int options = 4,
  double closeEnough = 0,
}) {
  final answers = [...pool]..shuffle(rng);
  final round = <ListenQuestion>[];
  final answered = <Phrase>{};
  final shown = <Phrase, int>{};
  for (final answer in answers) {
    if (round.length == count) break;
    // scored once per word (the comparison is not free on a cheap phone)
    final close = <Phrase, double>{
      for (final p in pool)
        if (p != answer && !sameForTheEar(p, answer) && !answered.contains(p))
          p: closeness(p, answer),
    };
    // written differently but said the same: not a fair wrong picture
    close.removeWhere((_, c) => c >= sameSound);
    final others = close.keys.toList();
    if (others.length < options - 1) continue;
    final chosen = <Phrase>[];
    if (round.length >= count ~/ 2) {
      final fresh = [
        for (final p in others)
          if ((shown[p] ?? 0) < maxShown) p,
      ];
      if (fresh.isNotEmpty) {
        final best = fresh.reduce((a, b) => close[b]! > close[a]! ? b : a);
        if (close[best]! >= closeEnough) chosen.add(best);
      }
    }
    others.shuffle(rng);
    // the least shown first (a stable order: the shuffle stays within)
    final byShown = <int, List<Phrase>>{};
    for (final p in others) {
      byShown.putIfAbsent(shown[p] ?? 0, () => []).add(p);
    }
    for (final n in byShown.keys.toList()..sort()) {
      for (final p in byShown[n]!) {
        if (chosen.length == options - 1) break;
        if (chosen.any((c) => c == p || sameForTheEar(c, p))) continue;
        chosen.add(p);
      }
    }
    if (chosen.length < options - 1) continue;
    answered.add(answer);
    for (final p in [answer, ...chosen]) {
      shown[p] = (shown[p] ?? 0) + 1;
    }
    round.add(ListenQuestion(answer, [answer, ...chosen]..shuffle(rng)));
  }
  final slots = answerSlots(round.length, options, rng);
  return [
    for (final (i, q) in round.indexed)
      ListenQuestion(q.answer, withAnswerAt(q.options, q.answer, slots[i])),
  ];
}

/// A wrong picture shown this often in a round is not the "sounds alike"
/// one any more.
const maxShown = 2;

/// Spelling this alike ([spellingCloseness]) is worth a look-alike in
/// "Word to picture": vier / Buch is not.
const readingCloseEnough = 0.5;

/// How alike two words are written, 0..1: 1 - edit distance / longer
/// length, ignoring capitals (Hase / Hose: 0.75).
double spellingCloseness(String a, String b) {
  final x = a.toLowerCase().runes.toList();
  final y = b.toLowerCase().runes.toList();
  final longer = math.max(x.length, y.length);
  if (longer == 0) return 1;
  var prev = List<int>.generate(y.length + 1, (j) => j);
  for (var i = 1; i <= x.length; i++) {
    final cur = List<int>.filled(y.length + 1, 0)..[0] = i;
    for (var j = 1; j <= y.length; j++) {
      cur[j] = math.min(
        math.min(prev[j] + 1, cur[j - 1] + 1),
        prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1),
      );
    }
    prev = cur;
  }
  return 1 - prev[y.length] / longer;
}

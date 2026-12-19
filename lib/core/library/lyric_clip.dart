import 'dart:math';

import 'lyrics.dart';

/// The part of a song that a lyric clip plays, in playback positions.
class ClipRange {
  static const shortest = 5000, longest = 30000, lead = 300, tail = 800;
  final int start, end;
  const ClipRange(this.start, this.end);
  int get length => end - start;

  /// Playback and lyric preview remain relative to the CUE track. Only the
  /// encoder adds the album-file position, exactly once.
  ClipRange inFile(int cueStart) {
    if (cueStart < 0) throw RangeError.value(cueStart, 'cueStart');
    return ClipRange(start + cueStart, end + cueStart);
  }

  /// Lines [first] to [last], shifted by the lyric [offset]. Null when the
  /// selection is too short. A long selection ends after [longest].
  static ClipRange? of(
    List<Lyric> lines,
    int first,
    int last,
    int offset,
    int songMs,
  ) {
    if (first < 0 || last < first || last >= lines.length) return null;
    final start = max(0, lines[first].ms + offset - lead);
    final next = last + 1 < lines.length
        ? lines[last + 1].ms + offset
        : lines[last].ms + offset + 4000;
    var end = min(next + tail, start + longest);
    if (songMs > 0) end = min(end, songMs);
    return end - start < shortest ? null : ClipRange(start, end);
  }
}

/// How much of [line] is sung at lyric time [ms], in UTF-16 units of its
/// text. A line without word times is either waiting or fully lit.
({int full, int word, int wordEnd, double fraction}) sung(
  Lyric line,
  int ms, {
  int? lineEnd,
}) {
  final words = line.words;
  final none = (full: 0, word: 0, wordEnd: 0, fraction: 0.0);
  final all = (
    full: line.text.length,
    word: line.text.length,
    wordEnd: line.text.length,
    fraction: 0.0,
  );
  if (ms < line.ms) return none;
  if (words.isEmpty || words.map((w) => w['text']).join() != line.text) {
    return all;
  }
  var at = 0;
  for (int i = 0; i < words.length; i++) {
    final word = words[i], text = word['text'] as String;
    final start = (word['start'] as num).toInt();
    if (ms < start) return (full: at, word: at, wordEnd: at, fraction: 0.0);
    final duration = word['duration'];
    final end = duration is num && duration > 0
        ? start + duration.toInt()
        : i + 1 < words.length
        ? (words[i + 1]['start'] as num).toInt()
        : min(start + 600, lineEnd ?? start + 600);
    if (ms < end && end > start) {
      return (
        full: at,
        word: at,
        wordEnd: at + text.length,
        fraction: (ms - start) / (end - start),
      );
    }
    at += text.length;
  }
  return all;
}

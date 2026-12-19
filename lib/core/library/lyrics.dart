import 'dart:convert';
import 'dart:math';

import '../db/store.dart';
import 'sylt.dart' show syncedLyricsPrefix;

class Lyric {
  final int ms;
  final String text, translation;
  final List<Json> words;
  const Lyric(
    this.ms,
    this.text, [
    this.translation = '',
    this.words = const [],
  ]);
  static int active(List<Lyric> lines, int position) {
    var lo = 0, hi = lines.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (lines[mid].ms <= position) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo - 1;
  }

  static List<Lyric> parse(Json raw) {
    final embedded = raw['lrc'];
    if (embedded is String &&
        embedded.startsWith(syncedLyricsPrefix) &&
        (raw['lines'] is! List || (raw['lines'] as List).isEmpty)) {
      try {
        if (embedded.length > 2097152) return const [];
        final decoded = jsonDecode(
          embedded.substring(syncedLyricsPrefix.length),
        );
        if (decoded is Map<String, dynamic> && decoded['lines'] is List) {
          return parse({
            'lines': decoded['lines'],
            'translation': raw['translation'] ?? '',
          });
        }
      } on FormatException {
        return const [];
      } on TypeError {
        return const [];
      }
      return const [];
    }
    if (raw['lines'] is List && (raw['lines'] as List).isNotEmpty) {
      final translations = _texts(raw['translation'] ?? '');
      final result = <Lyric>[];
      for (final item in raw['lines']) {
        final line = _line(object(item));
        result.add(
          line.translation.isEmpty && translations.containsKey(line.ms)
              ? Lyric(line.ms, line.text, translations[line.ms]!, line.words)
              : line,
        );
      }
      return result..sort((a, b) => a.ms.compareTo(b.ms));
    }
    final translation = _texts(raw['translation'] ?? '');
    return [
      for (final line in _lrc(raw['lrc'] ?? ''))
        translation.containsKey(line.ms)
            ? Lyric(line.ms, line.text, translation[line.ms]!, line.words)
            : line,
    ];
  }

  static Lyric _line(Json line) {
    final words = (line['words'] as List? ?? [])
        .map(object)
        .where((w) => w['text'] is String)
        .map(
          (w) => <String, dynamic>{
            ...w,
            'start': w['start'] is num
                ? w['start']
                : (line['start'] as num?)?.round() ?? 0,
          },
        )
        .toList();
    return Lyric(
      (line['start'] as num?)?.round() ?? 0,
      line['text'] ?? words.map((e) => e['text']).join(),
      line['translation'] ?? '',
      words,
    );
  }

  static final _stamp = RegExp(r'\[(\d+):(\d{1,2})(?:[.:](\d{1,3}))?\]');
  static final _leading = RegExp(
    r'^\s*(?:\[\d+:\d{1,2}(?:[.:]\d{1,3})?\]\s*)+',
  );

  /// Word times are written as `<00:12.30>` or, after the first text of a
  /// line, as `[00:12.30]`.
  static final _wordStamp = RegExp(
    r'[<\[](\d+):(\d{1,2})(?:[.:](\d{1,3}))?[>\]]',
  );

  static int _time(Match match) =>
      int.parse(match[1]!) * 60000 +
      int.parse(match[2]!) * 1000 +
      int.parse((match[3] ?? '').padRight(3, '0'));

  static Map<int, String> _texts(String text) => {
    for (final line in _lrc(text)) line.ms: line.text,
  };

  static List<Lyric> _lrc(String text) {
    final offset =
        int.tryParse(
          RegExp(r'\[offset:\s*([+-]?\d+)\s*\]').firstMatch(text)?[1] ?? '',
        ) ??
        0;
    final result = <int, Lyric>{};
    for (final line in text.split('\n')) {
      final head = _leading.firstMatch(line)?[0];
      if (head == null) continue;
      final times = [for (final m in _stamp.allMatches(head)) _time(m)];
      final (value, words) = _words(line.substring(head.length), times.first);
      if (value.isEmpty) continue;
      for (final time in times) {
        final at = time - offset, first = result[at];
        if (first != null) {
          // Many files put the translation on a second line with one time.
          if (first.text == value) continue;
          result[at] = Lyric(
            at,
            first.text,
            first.translation.isEmpty ? value : '${first.translation}\n$value',
            first.words,
          );
          continue;
        }
        result[at] = Lyric(at, value, '', [
          // A repeated line keeps its rhythm at the later time.
          for (final (start, word) in words)
            {'start': start - times.first + at, 'text': word},
        ]);
      }
    }
    if (result.isEmpty && text.trim().isNotEmpty) {
      return [Lyric(0, text.trim())];
    }
    return result.values.toList()..sort((a, b) => a.ms.compareTo(b.ms));
  }

  /// Splits one line into its text and the words with their own times.
  static (String, List<(int, String)>) _words(String body, int start) {
    final marks = _wordStamp.allMatches(body).toList();
    if (marks.isEmpty) return (body.trim(), const []);
    final words = <(int, String)>[];
    var at = start, from = 0;
    void add(int end) {
      final word = body.substring(from, end);
      if (word.trim().isEmpty) {
        // Keep a space between two marks with the previous word.
        if (word.isNotEmpty && words.isNotEmpty) {
          final (time, text) = words.removeLast();
          words.add((time, '${text.trimRight()} '));
        }
      } else {
        final joined = words.isEmpty || words.last.$2.endsWith(' ');
        words.add((at, joined ? word.trimLeft() : word));
      }
    }

    for (final mark in marks) {
      add(mark.start);
      at = _time(mark);
      from = mark.end;
    }
    add(body.length);
    if (words.isEmpty) return ('', const []);
    final (time, last) = words.removeLast();
    words.add((time, last.trimRight()));
    return (
      words.map((word) => word.$2).join(),
      // One word carries no more timing than the line itself.
      words.length < 2 ? const [] : words,
    );
  }
}

/// The lyrics as a manual match, with line [index] and its words moved by
/// [shift] milliseconds. Neighbouring lines keep their order.
Json nudged(List<Lyric> lines, int index, int shift) {
  final low = index > 0 ? lines[index - 1].ms + 1 : 0;
  final high = index + 1 < lines.length ? lines[index + 1].ms - 1 : null;
  final moved = lines[index].ms + shift;
  final at = high == null ? max(low, moved) : moved.clamp(low, max(low, high));
  final delta = at - lines[index].ms;
  return {
    'lines': [
      for (final (i, line) in lines.indexed)
        {
          'start': i == index ? at : line.ms,
          'text': line.text,
          'translation': line.translation,
          'words': [
            for (final word in line.words)
              {
                ...word,
                if (i == index) 'start': (word['start'] as num).toInt() + delta,
              },
          ],
        },
    ],
  };
}

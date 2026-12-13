import '../db/store.dart';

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
    if (raw['lines'] is List && (raw['lines'] as List).isNotEmpty) {
      final translations = _lrc(raw['translation'] ?? '');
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
    final lines = _lrc(raw['lrc'] ?? ''),
        translation = _lrc(raw['translation'] ?? '');
    return [
      for (final t in lines.keys.toList()..sort())
        Lyric(t, lines[t]!, translation[t] ?? ''),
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

  static Map<int, String> _lrc(String text) {
    final times = RegExp(r'\[(\d+):(\d{1,2})(?:[.:](\d{1,3}))?\]');
    final offset =
        int.tryParse(
          RegExp(r'\[offset:([+-]?\d+)\]').firstMatch(text)?[1] ?? '',
        ) ??
        0;
    final result = <int, String>{};
    for (final line in text.split('\n')) {
      final value = line.replaceAll(times, '').trim();
      if (value.isEmpty) continue;
      for (final match in times.allMatches(line)) {
        final t =
            int.parse(match[1]!) * 60000 +
            int.parse(match[2]!) * 1000 +
            int.parse((match[3] ?? '').padRight(3, '0'));
        result[t - offset] = value;
      }
    }
    if (result.isEmpty && text.trim().isNotEmpty) result[0] = text.trim();
    return result;
  }
}

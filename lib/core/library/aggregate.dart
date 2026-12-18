import '../db/store.dart';
import 'scanner.dart';

String _canonical(String s) =>
    normalize(s).replaceAll('（', '(').replaceAll('）', ')');

final _versions = RegExp(
  r'\b(live|remix|cover|acoustic|instrumental|demo|karaoke|edit|remaster(?:ed)?|mono|stereo|unplugged)\b|现场|翻唱|伴奏|纯音乐|重制|混音|不插电|原声版',
  caseSensitive: false,
);

/// The words in a title or album that tell two recordings apart.
Set<String> recordingVersions(String text) => {
  for (final m in _versions.allMatches(_canonical(text))) m[0]!,
};

String _version(Song s) => {
  ...recordingVersions('${s.title} ${s.album}'),
  if (s.meta['version'] is String) _canonical(s.meta['version']),
}.join('/');

/// Compare with the first recording, avoiding transitive drift across sources.
bool sameRecording(Song a, Song b) {
  if (a.key == b.key) return true;
  if (a.title.trim().isEmpty ||
      a.artist.trim().isEmpty ||
      _canonical(a.title) != _canonical(b.title) ||
      _canonical(a.artist) != _canonical(b.artist) ||
      _version(a) != _version(b)) {
    return false;
  }
  final left = a.meta['isrc']?.toString().trim().toUpperCase();
  final right = b.meta['isrc']?.toString().trim().toUpperCase();
  if (left != null && right != null && left.isNotEmpty && right.isNotEmpty) {
    return left == right &&
        (a.ms == 0 || b.ms == 0 || (a.ms - b.ms).abs() <= 2000);
  }
  return a.ms > 0 && b.ms > 0 && (a.ms - b.ms).abs() <= 1500;
}

class Recording {
  final List<Song> sources;
  Recording(Song first) : sources = [first];
  Song get first => sources.first;
}

List<Recording> aggregateRecordings(Iterable<Song> results) {
  final groups = <Recording>[];
  final candidates = <(String, String), List<Recording>>{};
  final seen = <String>{};
  for (final song in results) {
    if (!seen.add(song.key)) continue;
    final key = (_canonical(song.title), _canonical(song.artist));
    final bucket = candidates.putIfAbsent(key, () => []);
    final match = bucket.where((g) => sameRecording(g.first, song)).firstOrNull;
    if (match == null) {
      final next = Recording(song);
      groups.add(next);
      if (key.$1.isNotEmpty && key.$2.isNotEmpty) bucket.add(next);
    } else {
      match.sources.add(song);
    }
  }
  return groups;
}

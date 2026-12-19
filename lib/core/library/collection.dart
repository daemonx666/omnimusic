import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../db/store.dart';
import '../sync/journal.dart';
import 'aggregate.dart';
import 'health.dart';
import 'playlist_import.dart';
import 'scanner.dart';

class SmartRule {
  final String name, artist, genre, folder;
  final bool liked;
  final int days, minPlays, yearFrom, yearTo;
  const SmartRule({
    required this.name,
    this.artist = '',
    this.liked = false,
    this.days = 0,
    this.minPlays = 0,
    this.genre = '',
    this.folder = '',
    this.yearFrom = 0,
    this.yearTo = 0,
  });
  static int _int(Object? v) => v is int && v >= 0 && v < 10000 ? v : 0;
  static String _text(Object? v) => v is String && v.length <= 1024 ? v : '';
  factory SmartRule.parse(Json row) => SmartRule(
    name: row['name'],
    artist: row['artist'] ?? '',
    liked: row['liked'] == true,
    days: row['days'] ?? 0,
    minPlays: row['minPlays'] ?? 0,
    genre: _text(row['genre']),
    folder: _text(row['folder']),
    yearFrom: _int(row['yearFrom']),
    yearTo: _int(row['yearTo']),
  );
  Json get data => {
    'name': name,
    'artist': artist,
    'liked': liked,
    'days': days,
    'minPlays': minPlays,
    if (genre.isNotEmpty) 'genre': genre,
    if (folder.isNotEmpty) 'folder': folder,
    if (yearFrom > 0) 'yearFrom': yearFrom,
    if (yearTo > 0) 'yearTo': yearTo,
  };

  /// The folder that holds a local file, with the same separators everywhere.
  static String? folderOf(Song s) {
    final path = s.path;
    if (path == null || path.startsWith('content:')) return null;
    final end = path.replaceAll(r'\', '/').lastIndexOf('/');
    return end <= 0 ? null : path.replaceAll(r'\', '/').substring(0, end);
  }

  static List<String> genresOf(Song s) => s.libraryTags.genres;

  static int? yearOf(Song s) => s.libraryTags.year;

  bool get hasFilters =>
      artist.isNotEmpty ||
      genre.isNotEmpty ||
      folder.isNotEmpty ||
      liked ||
      days > 0 ||
      minPlays > 0 ||
      yearFrom > 0 ||
      yearTo > 0;

  bool get validYears =>
      (yearFrom == 0 || yearFrom >= 1000 && yearFrom <= 9999) &&
      (yearTo == 0 || yearTo >= 1000 && yearTo <= 9999) &&
      (yearFrom == 0 || yearTo == 0 || yearFrom <= yearTo);

  bool _fits(Song s, String genreKey) {
    if (folder.isNotEmpty) {
      final at = folderOf(s);
      // The folder and everything below it.
      if (at == null || at != folder && !at.startsWith('$folder/')) {
        return false;
      }
    }
    if (genre.isEmpty && yearFrom == 0 && yearTo == 0) return true;
    final tags = s.libraryTags;
    if (genre.isNotEmpty && !tags.genres.any((g) => normalize(g) == genreKey)) {
      return false;
    }
    if (yearFrom == 0 && yearTo == 0) return true;
    final year = tags.year;
    return year != null && year >= yearFrom && (yearTo == 0 || year <= yearTo);
  }

  List<Song> select(
    Iterable<Song> songs,
    Set<String> likes,
    Map<String, int> plays, {
    int? today,
    bool rankByPlays = true,
  }) {
    final earliest = (today ?? now()) - days * Duration.millisecondsPerDay;
    final match = normalize(artist), genreKey = normalize(genre);
    final chosen = songs
        .where(
          (s) =>
              (!liked || likes.contains(s.key)) &&
              (match.isEmpty || normalize(s.artist).contains(match)) &&
              (days == 0 || s.added >= earliest) &&
              (plays[s.key] ?? 0) >= minPlays &&
              _fits(s, genreKey),
        )
        .toList();
    if (rankByPlays && minPlays > 0) {
      chosen.sort((a, b) => (plays[b.key] ?? 0).compareTo(plays[a.key] ?? 0));
    }
    return chosen;
  }
}

enum Reason { liked, artist, familiar, discovery, shuffle }

typedef Pick = ({Song song, Reason reason});
String _artistKey(Song s) => s.artist.isEmpty ? s.key : normalize(s.artist);

List<Pick> recommend(
  List<Song> local,
  Set<String> likes,
  Map<String, int> plays, {
  required bool personalize,
  required int seed,
  Set<String> fewer = const {},
  Set<String> avoid = const {},
  int count = 24,
}) {
  if (local.isEmpty || count < 1) return [];
  final random = Random(seed);
  final affinity = <String, int>{};
  if (personalize) {
    for (final s in local) {
      final weight =
          (likes.contains(s.key) ? 3 : 0) + min<int>(3, plays[s.key] ?? 0);
      if (weight > 0 && s.artist.isNotEmpty) {
        affinity.update(
          _artistKey(s),
          (v) => min(8, v + weight),
          ifAbsent: () => weight,
        );
      }
    }
  }
  final weighted = <({double score, Pick pick})>[];
  for (final s in local) {
    var score = random.nextDouble() * 10;
    var reason = Reason.shuffle;
    if (personalize) {
      final favor = affinity[_artistKey(s)] ?? 0;
      if (likes.contains(s.key)) {
        score += 4;
        reason = Reason.liked;
      } else if (favor > 0) {
        score += min(5, favor);
        reason = Reason.artist;
      } else if ((plays[s.key] ?? 0) > 0) {
        score += 1;
        reason = Reason.familiar;
      } else {
        score += 2;
        reason = Reason.discovery;
      }
      if (fewer.contains(_artistKey(s))) score -= 18;
    }
    if (personalize && avoid.contains(s.key)) score -= 30;
    weighted.add((score: score, pick: (song: s, reason: reason)));
  }
  weighted.sort((a, b) => b.score.compareTo(a.score));
  final selected = <Pick>[], later = <Pick>[];
  final used = <String, int>{};
  for (final candidate in weighted) {
    final item = candidate.pick;
    final artist = _artistKey(item.song);
    if ((used[artist] ?? 0) < 2) {
      used[artist] = (used[artist] ?? 0) + 1;
      selected.add(item);
      if (selected.length == count) break;
    } else {
      later.add(item);
    }
  }
  selected.addAll(later.take(count - selected.length));
  return selected;
}

class CollectionTools {
  final Journal journal;
  Store get db => journal.db;
  CollectionTools(this.journal);
  final rules = <String, SmartRule>{};
  final reduced = <String>{};
  String? lastSnapshot;
  Future<void> load() async {
    for (final e in (await db.records('smart')).entries) {
      rules[e.key] = SmartRule.parse(e.value);
    }
    reduced.addAll(
      List<String>.from((await db.read('app', 'fewer'))['artists'] ?? []),
    );
    lastSnapshot = (await db.read('app', 'snapshot'))['id'];
  }

  Future<void> reduce(Song song) async {
    reduced.add(_artistKey(song));
    await db.put('app', 'fewer', {'artists': reduced.toList()});
  }

  Future<void> clearReduced() async {
    await db.remove('app', 'fewer');
    reduced.clear();
  }

  Future<void> saveRule(String id, SmartRule rule) async {
    if (rule.name.trim().isEmpty ||
        rule.days < 0 ||
        rule.minPlays < 0 ||
        !rule.validYears) {
      throw const FormatException('Invalid rule');
    }
    await db.put('smart', id, rule.data);
    rules[id] = rule;
  }

  Future<void> forgetRule(String id) async {
    await db.remove('smart', id);
    rules.remove(id);
  }

  String _digest(Mix mix) => sha256
      .convert(utf8.encode(jsonEncode([mix.name, mix.entries])))
      .toString();
  Future<String> freeze(String name, List<Song> songs) async {
    if (name.trim().isEmpty || songs.isEmpty) {
      throw const FormatException('Empty snapshot');
    }
    final id = uid();
    await db.transaction(() async {
      await journal.batch([
        {'type': 'create', 'list': id, 'item': uid(), 'name': name.trim()},
        for (final song in songs)
          {'type': 'add', 'list': id, 'item': uid(), 'song': song.publicData},
      ]);
      await db.put('app', 'snapshot', {
        'id': id,
        'digest': _digest(journal.playlists[id]!),
      });
    });
    lastSnapshot = id;
    return id;
  }

  /// Creates a playlist from matched tracks. Songs that were not found are
  /// kept aside on this device, so a later search can put them in place.
  Future<String> importList(String name, List<(ListedTrack, Song?)> rows) =>
      _import(null, name, rows);

  Future<void> resumeImport(String list, List<(ListedTrack, Song?)> rows) =>
      _import(list, '', rows);

  Future<String> _import(
    String? list,
    String name,
    List<(ListedTrack, Song?)> rows,
  ) async {
    final found = rows.where((row) => row.$2 != null);
    if (list == null && (name.trim().isEmpty || found.isEmpty)) {
      throw const FormatException('Empty snapshot');
    }
    if (list != null && !journal.playlists.containsKey(list)) {
      throw StateError('Playlist has changed');
    }
    final id = list ?? uid();
    final places = list == null ? null : await _pending(list);
    if (places != null && places.length != rows.length) {
      throw StateError('Playlist has changed');
    }
    for (final row in found) {
      await db.retainSource(row.$2!);
    }
    await db.transaction(() async {
      // Work backwards: a missing song belongs in front of the next entry.
      final edits = <Json>[], missing = <Json>[];
      String? next, gap;
      for (int i = rows.length - 1; i >= 0; i--) {
        final (track, song) = rows[i];
        final place = places?[i]['before'] as String?;
        if (places != null && place != gap) next = null;
        gap = place;
        if (song == null) {
          missing.add({...track.data, 'before': next ?? place});
          continue;
        }
        final item = uid();
        edits.add({
          'type': 'add',
          'list': id,
          'item': item,
          'before': ?place,
          'song': song.publicData,
        });
        next = item;
      }
      await journal.batch([
        if (list == null)
          {'type': 'create', 'list': id, 'item': uid(), 'name': name.trim()},
        ...edits.reversed,
      ]);
      if (missing.isEmpty) {
        await db.remove('imports', id);
      } else {
        await db.put('imports', id, {'tracks': missing.reversed.toList()});
      }
    });
    return id;
  }

  Future<List<Json>> _pending(String list) async {
    final rows = (await db.read('imports', list))['tracks'];
    return rows is List ? rows.map(object).toList() : const [];
  }

  /// The songs an import could not find yet.
  Future<List<ListedTrack>> pendingImport(String list) async => [
    for (final row in await _pending(list)) ListedTrack.parse(row),
  ];

  Future<void> forgetImport(String list) => db.remove('imports', list);

  Future<void> undoFreeze() async {
    final record = await db.read('app', 'snapshot');
    final mix = journal.playlists[record['id']];
    if (mix == null || _digest(mix) != record['digest']) {
      throw StateError('Playlist has changed');
    }
    await journal.edit('delete', list: mix.id);
    await db.remove('app', 'snapshot');
    lastSnapshot = null;
  }

  Future<List<({Song song, List<String> paths})>> duplicates(
    List<Song> local,
  ) async {
    final groups = aggregateRecordings(local);
    final byKey = <String, List<String>>{};
    for (final row in await db.rows(
      'SELECT track,path FROM files ORDER BY path',
    )) {
      byKey.putIfAbsent(row['track'], () => []).add(row['path']);
    }
    final result = <({Song song, List<String> paths})>[];
    for (final group in groups) {
      final paths = group.sources
          .expand((s) => byKey[s.key] ?? <String>[])
          .toSet()
          .toList();
      if (paths.length > 1) result.add((song: group.first, paths: paths));
    }
    return result;
  }

  Future<void> rematch(
    String list,
    String item,
    String expected,
    Song next, {
    bool restoring = false,
  }) async {
    final mix = journal.playlists[list];
    if (mix == null || mix.entries[item] != expected) {
      throw StateError('Playlist has changed');
    }
    final key = '$list/$item';
    if (next.key.startsWith('lan:')) {
      throw const FormatException('Shared session');
    }
    final order = mix.entries.keys.toList();
    final i = order.indexOf(item);
    final before = i + 1 < order.length ? order[i + 1] : null;
    await db.retainSource(next);
    await db.transaction(() async {
      final old = await db.read('origins', key);
      if (restoring) {
        if (old['original'] != next.key || old['selected'] != expected) {
          throw StateError('Playlist has changed');
        }
        await db.remove('origins', key);
      } else {
        await db.put('origins', key, {
          'original': old['selected'] == expected ? old['original'] : expected,
          'selected': next.key,
        });
      }
      await journal.edit(
        'move',
        list: list,
        item: item,
        before: before,
        song: next,
      );
    });
  }

  Future<String?> original(String list, String item, String current) async {
    final data = await db.read('origins', '$list/$item');
    return data['selected'] == current ? data['original'] : null;
  }

  Future<String> export(Mix mix, Map<String, Song> known) async {
    final origins = await db.records('origins');
    final tracks = <Json>[];
    for (final entry in mix.entries.entries) {
      final song = known[entry.value];
      if (song == null) throw StateError('Track unavailable');
      final history = origins['${mix.id}/${entry.key}'];
      tracks.add({
        ...song.publicData,
        'title': scrub(song.title),
        'artist': scrub(song.artist),
        'album': scrub(song.album),
        if (song.quality != null) 'quality': song.quality,
        if (history != null && history['selected'] == song.key)
          'original': publicTrackKey(history['original']),
      });
    }
    return const JsonEncoder.withIndent('  ').convert({
      'format': 'omnimusic.playlist.v1',
      'name': scrub(mix.name),
      'tracks': tracks,
    });
  }
}

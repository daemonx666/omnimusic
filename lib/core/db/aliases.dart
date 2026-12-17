import 'dart:convert';

import 'store.dart';

/// Local track keys come from tags. Once a file is in the library its key
/// stays with the path, so editing tags never moves likes or playlists. An
/// alias remembers the key the new tags would produce. A moved, re-imported or
/// restored copy of the file then finds the original track again.
extension TrackAliases on Store {
  static const bucket = 'trackAlias';

  Future<Map<String, String>> aliasesFor(Iterable<String> keys) async {
    final wanted = keys.where((k) => k.startsWith('l:')).toSet().toList();
    final result = <String, String>{};
    for (int i = 0; i < wanted.length; i += 192) {
      final part = wanted.sublist(i, (i + 192).clamp(0, wanted.length));
      final marks = List.filled(part.length, '?').join(',');
      for (final row in await rows(
        'SELECT id,body FROM records WHERE bucket=? AND id IN ($marks)',
        [bucket, ...part],
      )) {
        final key = object(jsonDecode(row['body']))['key'];
        if (key is String) result[row['id']] = key;
      }
    }
    return result;
  }

  Future<void> rememberAlias(String computed, String key) async {
    if (computed == key || !computed.startsWith('l:')) return;
    // These tags already belong to another file in the library. Pointing them
    // here would merge two different tracks.
    final taken = await rows('SELECT 1 FROM files WHERE track=? LIMIT 1', [
      computed,
    ]);
    if (taken.isNotEmpty) return;
    await put(bucket, computed, {'key': key});
  }

  Future<void> forgetAlias(String computed, String key) async {
    if ((await aliasesFor([computed]))[computed] == key) {
      await remove(bucket, computed);
    }
  }

  /// Moves files and listening history from one local track to another.
  Future<void> mergeTrack(String from, String to) => transaction(() async {
    if (from == to) return;
    await customStatement(
      'INSERT INTO tracks(key,title,artist,album,duration,added,meta) '
      'SELECT ?,title,artist,album,duration,added,meta FROM tracks WHERE key=? '
      'ON CONFLICT(key) DO UPDATE SET title=excluded.title,artist=excluded.artist,'
      'album=excluded.album,duration=excluded.duration,meta=excluded.meta',
      [to, from],
    );
    await customStatement('UPDATE files SET track=? WHERE track=?', [to, from]);
    await customStatement(
      'INSERT INTO history(track,played,plays) SELECT ?,played,plays FROM history WHERE track=? '
      'ON CONFLICT(track) DO UPDATE SET played=max(history.played,excluded.played),plays=history.plays+excluded.plays',
      [to, from],
    );
    await customStatement('DELETE FROM history WHERE track=?', [from]);
    await customStatement(
      "UPDATE OR IGNORE records SET id=? WHERE id=? AND bucket IN ('gain','lyrics','lyricBinding','lyricTiming')",
      [to, from],
    );
  });

  /// Applies aliases that arrived after the files had already been scanned.
  Future<void> applyAliases() async {
    final pending = await rows(
      'SELECT r.id,r.body FROM records r WHERE r.bucket=? AND EXISTS (SELECT 1 FROM files f WHERE f.track=r.id)',
      [bucket],
    );
    for (final row in pending) {
      final key = object(jsonDecode(row['body']))['key'];
      if (key is String && key.startsWith('l:')) {
        await mergeTrack(row['id'], key);
      }
    }
  }
}

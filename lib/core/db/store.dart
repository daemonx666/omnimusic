import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:uuid/uuid.dart';

import '../library/health.dart';
import 'record_protection.dart';

typedef Json = Map<String, dynamic>;
String uid() => const Uuid().v4();
int now() => DateTime.now().millisecondsSinceEpoch;
Json object(dynamic v) => Map<String, dynamic>.from(v as Map);

String publicTrackKey(String key) {
  if (!key.startsWith('p:')) return key;
  final end = key.indexOf(':', 2);
  if (end < 3) return key;
  final raw = key.substring(end + 1);
  if (RegExp(r'^opaque\.[0-9a-f]{64}$').hasMatch(raw)) return key;
  final encoded = RegExp(
    r'^(?:[a-f0-9]{32}|[a-f0-9]{40}|[a-f0-9]{64})$',
    caseSensitive: false,
  );
  final credential = RegExp(
    r'^(?:https?|file|data|bearer|token|authorization|sk[_-]|github_pat_|gh[pousr]_|eyJ|secret|api[_-]?key)',
    caseSensitive: false,
  );
  if (!credential.hasMatch(raw) &&
      (encoded.hasMatch(raw) || RegExp(r'^[\w.:-]{1,24}$').hasMatch(raw))) {
    return key;
  }
  return '${key.substring(0, end + 1)}opaque.${sha256.convert(utf8.encode(raw))}';
}

class Store extends GeneratedDatabase {
  Future<void> Function(String, String)? writePrivate;
  Future<String?> Function(String)? readPrivate;
  Future<String> resolveSourceId(Song song) async {
    if (song.privateId != null || !song.sourceId.startsWith('opaque.')) {
      return song.sourceId;
    }
    final value = await readPrivate?.call(song.key);
    if (value == null ||
        publicTrackKey('p:${song.plugin}:$value') != song.key) {
      throw StateError('Rematch this track');
    }
    return value;
  }

  Store(File file) : super(NativeDatabase.createInBackground(file));
  Store.memory() : super(NativeDatabase.memory());
  @override
  int get schemaVersion => 2;
  @override
  Iterable<TableInfo<Table, dynamic>> get allTables => const [];
  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      for (final sql in _schema) {
        await customStatement(sql);
      }
    },
    onUpgrade: (m, from, to) async {
      if (from == 1 && to == 2) {
        await customStatement(
          'ALTER TABLE history ADD COLUMN plays INTEGER NOT NULL DEFAULT 1',
        );
        return;
      }
      throw StateError('Unsupported schema $from → $to');
    },
    beforeOpen: (d) async {
      await customStatement('PRAGMA foreign_keys=ON');
      if (Platform.isAndroid || Platform.isIOS) {
        await customStatement('PRAGMA cache_size=-768');
      }
    },
  );
  static const _schema = [
    'CREATE TABLE tracks (key TEXT PRIMARY KEY, title TEXT NOT NULL, artist TEXT NOT NULL, album TEXT NOT NULL, duration INTEGER NOT NULL, added INTEGER NOT NULL, meta TEXT NOT NULL)',
    'CREATE INDEX album_artist ON tracks(album,artist)',
    'CREATE TABLE files (path TEXT PRIMARY KEY, root TEXT NOT NULL, track TEXT NOT NULL REFERENCES tracks(key), stamp TEXT NOT NULL, cover TEXT, lyrics TEXT)',
    'CREATE INDEX by_track ON files(track)',
    'CREATE INDEX by_root ON files(root)',
    'CREATE TABLE records (bucket TEXT NOT NULL, id TEXT NOT NULL, body TEXT NOT NULL, PRIMARY KEY(bucket,id))',
    'CREATE TABLE sync_ops (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE NOT NULL, clock TEXT NOT NULL, device TEXT NOT NULL, payload TEXT NOT NULL)',
    'CREATE INDEX replay ON sync_ops(clock,device,id)',
    'CREATE TABLE history (track TEXT PRIMARY KEY REFERENCES tracks(key), played INTEGER NOT NULL, plays INTEGER NOT NULL DEFAULT 1)',
    'CREATE INDEX recent ON history(played DESC)',
  ];
  Future<List<Json>> rows(String sql, [List<Object> args = const []]) async =>
      (await customSelect(
        sql,
        variables: [
          for (final a in args)
            if (a is int)
              Variable.withInt(a)
            else
              Variable.withString(a as String),
        ],
      ).get()).map((e) => e.data).toList();
  RecordProtection? protection;
  Future<void> put(String bucket, String id, Object data) async {
    var body = jsonEncode(data);
    final vault = protection;
    if (vault != null &&
        data is Map &&
        RecordProtection.sensitive(bucket, data)) {
      body = await vault.seal(bucket, id, body);
    }
    await customStatement('INSERT OR REPLACE INTO records VALUES(?,?,?)', [
      bucket,
      id,
      body,
    ]);
  }

  Future<Json> _decode(String bucket, String id, String raw) async {
    final vault = protection;
    if (raw.startsWith(RecordProtection.prefix)) {
      if (vault == null) throw StateError('Secure storage unavailable');
      return object(jsonDecode(await vault.open(bucket, id, raw)));
    }
    final data = object(jsonDecode(raw));
    if (vault != null && RecordProtection.sensitive(bucket, data)) {
      final encrypted = await vault.seal(bucket, id, raw);
      // Compare with the old value so lazy migration cannot overwrite an edit.
      await customStatement(
        'UPDATE records SET body=? WHERE bucket=? AND id=? AND body=?',
        [encrypted, bucket, id, raw],
      );
    }
    return data;
  }

  Future<void> remove(String bucket, String id) => customStatement(
    'DELETE FROM records WHERE bucket=? AND id=?',
    [bucket, id],
  );
  Future<Map<String, Json>> records(
    String bucket, {
    void Function(String)? locked,
  }) async {
    final result = <String, Json>{};
    for (final row in await rows('SELECT id,body FROM records WHERE bucket=?', [
      bucket,
    ])) {
      final id = row['id'] as String;
      try {
        result[id] = await _decode(bucket, id, row['body']);
      } catch (_) {
        if (locked == null) rethrow;
        locked(id);
      }
    }
    return result;
  }

  Future<Json> read(String bucket, String id) async {
    final result = await rows(
      'SELECT body FROM records WHERE bucket=? AND id=?',
      [bucket, id],
    );
    return result.isEmpty
        ? {}
        : await _decode(bucket, id, result.first['body']);
  }

  static const _trackInsert =
      'INSERT INTO tracks VALUES(?,?,?,?,?,?,?) ON CONFLICT(key) DO ';
  static const _trackUpdate =
      'UPDATE SET title=excluded.title,artist=excluded.artist,album=excluded.album,duration=excluded.duration,meta=excluded.meta';
  Future<void> saveScanned(String root, List<Json> entries) =>
      batch((statements) {
        final added = now();
        for (final row in entries) {
          statements.customStatement(_trackInsert + _trackUpdate, [
            row['key'],
            row['title'],
            row['artist'],
            row['album'],
            row['duration'],
            added,
            row['meta'],
          ]);
          statements.customStatement(
            'INSERT OR REPLACE INTO files VALUES(?,?,?,?,?,?)',
            [
              row['path'],
              root,
              row['key'],
              row['stamp'],
              row['cover'],
              row['lyrics'],
            ],
          );
        }
      });

  Future<void> saveTrack(Song song, {bool replace = true}) async {
    await customStatement(_trackInsert + (replace ? _trackUpdate : 'NOTHING'), [
      song.key,
      song.title,
      song.artist,
      song.album,
      song.ms,
      song.added,
      jsonEncode(song.meta),
    ]);
  }

  Future<void> protectIdentifiers() async {
    if (writePrivate == null) return;
    final rowsToUpdate = await rows(
      "SELECT key FROM tracks WHERE key LIKE 'p:%'",
    );
    for (final row in rowsToUpdate) {
      final key = row['key'] as String;
      final safe = publicTrackKey(key);
      if (key == safe) continue;
      final raw = key.substring(key.indexOf(':', 2) + 1);
      await writePrivate!(safe, raw);
      await transaction(() async {
        await customStatement('PRAGMA defer_foreign_keys=ON');
        final existing = await rows('SELECT key FROM tracks WHERE key=?', [
          safe,
        ]);
        if (existing.isEmpty) {
          await customStatement('UPDATE tracks SET key=? WHERE key=?', [
            safe,
            key,
          ]);
          await customStatement('UPDATE history SET track=? WHERE track=?', [
            safe,
            key,
          ]);
        } else {
          await customStatement(
            'INSERT INTO history(track,played,plays) SELECT ?,played,plays FROM history WHERE track=? '
            'ON CONFLICT(track) DO UPDATE SET played=max(history.played,excluded.played),plays=max(history.plays,excluded.plays)',
            [safe, key],
          );
        }
        await customStatement('UPDATE files SET track=? WHERE track=?', [
          safe,
          key,
        ]);
        await customStatement(
          "UPDATE OR IGNORE records SET id=? WHERE id=? AND bucket IN ('gain','lyrics','lyricBinding','lyricTiming')",
          [safe, key],
        );
      });
    }
  }

  Future<void> recordPlay(String key) async {
    if (key.isEmpty) throw ArgumentError('Empty track key');
    await customStatement(
      'INSERT INTO history(track,played,plays) VALUES(?,?,1) '
      'ON CONFLICT(track) DO UPDATE SET played=excluded.played,plays=history.plays+1',
      [key, now()],
    );
  }

  Future<void> retainSource(Song song) async {
    final safe = publicTrackKey(song.key);
    if (safe != song.key) {
      song = Song(
        safe,
        scrub(song.title),
        artist: scrub(song.artist),
        album: scrub(song.album),
        ms: song.ms,
        privateId: song.sourceId,
        path: song.path,
        cover: song.cover,
        added: song.added,
        meta: song.meta,
      );
    }
    if (song.plugin == null && !song.key.startsWith('lan:')) return;
    if (song.privateId != null) {
      if (writePrivate == null) throw StateError('Secure storage unavailable');
      await writePrivate!(song.key, song.privateId!);
    }
    await saveTrack(song, replace: false);
    if (song.path != null || song.meta.isEmpty) return;
    // Preserve private, device-local playback fields when the sync log only knew the public track.
    await customStatement(
      'UPDATE tracks SET meta=? WHERE key=? AND NOT EXISTS (SELECT 1 FROM files WHERE track=?)',
      [jsonEncode(song.meta), song.key, song.key],
    );
  }

  Future<List<Song>> library() => transaction(() async {
    // Read a consistent snapshot in bounded pages, then release each batch of
    // raw rows before decoding the next. Keep insertion order for equal dates.
    const pageSize = 256;
    int? after;
    final dates = <int, List<Song>>{};
    final common = <String, String>{};
    String intern(String s) => common.putIfAbsent(s, () => s);
    // The search letters and byte count distinguish otherwise identical
    // metadata. Share only the remaining immutable JSON, never a mutable map.
    // A library full of distinct/custom tags must not grow the pool unbounded.
    final templates = <String, String>{};
    String pooled(String raw) {
      if (raw.length > 512) return raw;
      final existing = templates[raw];
      if (existing != null) return existing;
      if (templates.length < 512) templates[raw] = raw;
      return raw;
    }

    const compact =
        r"t.key GLOB 'l:*' AND json_type(t.meta,'$.initials')='text' "
        r"AND json_type(t.meta,'$.size')='integer' "
        r"AND typeof(json_extract(t.meta,'$.size'))='integer'";
    for (;;) {
      final page = await rows(
        "SELECT t.rowid AS seq,t.key,t.title,t.artist,t.album,t.duration,t.added,f.path,f.cover, "
        "CASE WHEN $compact THEN json_remove(t.meta,'\$.initials','\$.size') ELSE t.meta END AS meta, "
        "CASE WHEN $compact THEN json_extract(t.meta,'\$.size') END AS fileBytes, "
        "json_extract(t.meta,'\$.initials') AS letters "
        "FROM tracks t LEFT JOIN files f ON f.path = (SELECT min(path) FROM files WHERE track=t.key) "
        "${after == null ? '' : 'WHERE t.rowid > ? '}ORDER BY t.rowid LIMIT $pageSize",
        [?after],
      );
      for (final r in page) {
        final song = (r['key'] as String).startsWith('l:')
            ? Song._indexed(r, intern, pooled(r['meta']))
            : Song.fromRow(r);
        (dates[song.added] ??= []).add(song);
      }
      if (page.length < pageSize) break;
      after = page.last['seq'] as int;
    }
    final sorted = dates.keys.toList()..sort((a, b) => b.compareTo(a));
    return [for (final date in sorted) ...dates[date]!];
  });
}

class Song {
  final String key, title, artist, album;
  final int ms, added;
  final String? path, cover, privateId;
  // A row starts with compact JSON. Only a track opened for details or
  // source comparison needs its own mutable, decoded metadata.
  Object _metadata;
  final String? _letters;
  final int? _fileBytes;
  Json get meta {
    final stored = _metadata;
    if (stored is! String) return stored as Json;
    final result = jsonDecode(stored) as Json;
    if (_fileBytes != null) {
      result['initials'] = _letters;
      result['size'] = _fileBytes;
    }
    _metadata = result;
    return result;
  }

  String get searchInitials => _letters ?? meta['initials']?.toString() ?? '';

  /// Browsing facets touches every row. Do not pin all the decoded maps in
  /// memory just because the user opened a filter once.
  ({List<String> genres, int? year}) get libraryTags {
    final raw = _metadata;
    final fields = raw is String ? jsonDecode(raw) as Json : raw as Json;
    final values = fields['genres'], year = fields['year'];
    return (
      genres: [
        if (values is List)
          for (final g in values)
            if (g is String && g.trim().isNotEmpty) g.trim(),
      ],
      year: year is int && year > 0 ? year : null,
    );
  }

  Song._indexed(Json row, String Function(String) intern, String encoded)
    : key = row['key'],
      title = row['title'],
      artist = intern(row['artist'] ?? ''),
      album = intern(row['album'] ?? ''),
      ms = row['duration'] ?? 0,
      added = row['added'],
      path = row['path'],
      cover = row['cover'] == null ? null : intern(row['cover']),
      _metadata = encoded,
      _fileBytes = row['fileBytes'],
      _letters = row['letters']?.toString() ?? '',
      privateId = null;

  Song(
    this.key,
    this.title, {
    this.artist = '',
    this.album = '',
    this.ms = 0,
    this.path,
    this.cover,
    this.privateId,
    Json meta = const {},
    int? added,
  }) : _metadata = meta,
       _letters = null,
       _fileBytes = null,
       added = added ?? now();
  String? get plugin => key.startsWith('p:') ? key.split(':')[1] : null;

  /// Where this song starts inside its file when a cue sheet split it.
  int get cueStart => (meta['cueStart'] as num?)?.toInt() ?? 0;
  int? get cueEnd => (meta['cueEnd'] as num?)?.toInt();
  bool get isPart => meta['cueStart'] != null;
  String get sourceId => privateId ?? key.split(':').skip(2).join(':');
  String? get quality => meta['selectedQuality'] as String?;
  List<String> get qualities =>
      List<String>.from(meta['qualities'] ?? const []);
  Song withQuality(String? value) => Song(
    key,
    title,
    artist: artist,
    album: album,
    ms: ms,
    added: added,
    path: path,
    cover: cover,
    privateId: privateId,
    meta: {...meta, 'selectedQuality': value},
  );
  Json get pluginData => {
    ...?meta['sourceFields'] as Json?,
    'id': sourceId,
    'title': title,
    'artist': artist,
    'album': album,
    'duration': ms,
  };
  Json get publicData => {
    'key': publicTrackKey(key),
    'title': scrub(title),
    'artist': scrub(artist),
    'album': scrub(album),
    'duration': ms,
  };
  factory Song.fromRow(Json r) => Song(
    r['key'],
    r['title'],
    artist: r['artist'] ?? '',
    album: r['album'] ?? '',
    ms: r['duration'] ?? 0,
    added: r['added'],
    path: r['path'],
    cover: r['cover'],
    meta: r['meta'] == null ? {} : object(jsonDecode(r['meta'])),
  );
  static String? safeImage(dynamic value) {
    if (value is! String) return null;
    final uri = Uri.tryParse(value);
    return uri != null &&
            uri.scheme == 'https' &&
            uri.host.isNotEmpty &&
            uri.userInfo.isEmpty &&
            !uri.hasQuery &&
            !uri.hasFragment
        ? value
        : null;
  }

  factory Song.online(String plugin, Json v) {
    final id = v['id'];
    if (id == null || '$id'.isEmpty) {
      throw const FormatException('Missing track id');
    }
    final a = v['album'];
    final available = v['qualities'] ?? v['qualityOptions'];
    final qualities = <String>{};
    if (available is List || available is Map) {
      for (final entry
          in available is Map ? available.keys : available as List) {
        final value = entry is Map ? entry['id'] ?? entry['quality'] : entry;
        if (value is String &&
            RegExp(r'^[a-zA-Z0-9_.-]{1,32}$').hasMatch(value)) {
          qualities.add(value);
        }
      }
    }
    final rawKey = 'p:$plugin:$id';
    final key = publicTrackKey(rawKey);
    return Song(
      key,
      v['name'] ?? v['title'] ?? (rawKey == key ? '$id' : plugin),
      privateId: rawKey == key ? null : id.toString(),
      artist: v['artists'] is List
          ? (v['artists'] as List)
                .map((e) => e is Map ? e['name'] : e)
                .join(', ')
          : v['artist'] ?? '',
      album: a is Map ? a['name'] ?? '' : a ?? '',
      ms: (v['duration'] as num?)?.round() ?? 0,
      meta: {
        'image': ?safeImage(
          v['cover'] ?? v['artwork'] ?? (a is Map ? a['cover'] : null),
        ),
        if (qualities.isNotEmpty) 'qualities': qualities.toList(),
        if (v['isrc'] is String) 'isrc': v['isrc'],
        if (v['version'] is String) 'version': v['version'],
        'sourceFields': {
          for (final key in [
            'mid',
            'songmid',
            'songId',
            'hash',
            'albumId',
            'platform',
            'source',
            'copyrightId',
            'mediaId',
          ])
            if (v[key] is num ||
                v[key] is String &&
                    RegExp(r'^[a-zA-Z0-9_.-]{1,128}$').hasMatch(v[key]) &&
                    publicTrackKey('p:field:${v[key]}') == 'p:field:${v[key]}')
              key: v[key],
        },
      },
    );
  }
}

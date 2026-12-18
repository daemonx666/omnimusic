import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show MigrationStrategy;
import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/library/aggregate.dart';
import 'package:omnimusic/core/library/collection.dart';
import 'package:omnimusic/core/library/health.dart';
import 'package:omnimusic/core/library/lyrics.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/workspace.dart';

class _LegacyStore extends Store {
  _LegacyStore(super.file);
  @override
  int get schemaVersion => 1;
  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await customStatement(
        'CREATE TABLE history (track TEXT PRIMARY KEY,played INTEGER NOT NULL)',
      );
      await customStatement("INSERT INTO history VALUES('l:a',1234)");
    },
  );
}

void main() {
  test(
    'v1 history gains one play, preserves timestamp and continues counting',
    () async {
      final file = File(
        '${Directory.systemTemp.createTempSync('omni-v1').path}/legacy.db',
      );
      final legacy = _LegacyStore(file);
      expect(
        (await legacy.rows('SELECT played FROM history')).single['played'],
        1234,
      );
      await legacy.close();
      final db = Store(file);
      addTearDown(db.close);
      expect((await db.rows('SELECT * FROM history')).single, {
        'track': 'l:a',
        'played': 1234,
        'plays': 1,
      });
      await db.recordPlay('l:a');
      expect((await db.rows('SELECT plays FROM history')).single['plays'], 2);
      expect((await db.rows('PRAGMA user_version')).single['user_version'], 2);
    },
  );
  test(
    'recording groups preserve version, artist, duration and ambiguous items',
    () {
      Song s(
        String id, {
        String artist = 'River',
        String album = 'Album',
        int ms = 100000,
      }) => Song('p:$id:1', 'Blue', artist: artist, album: album, ms: ms);
      final first = s('a');
      final list = aggregateRecordings([
        first,
        first,
        s('b', ms: 101000),
        s('c', album: 'Blue Live'),
        s('e', artist: 'Bay'),
        s('f', ms: 0),
        s('g', ms: 102000),
        s('h', artist: ''),
        s('i', artist: ''),
      ]);
      expect(list, hasLength(7));
      expect(list.first.sources.map((e) => e.plugin), ['a', 'b']);
      final left = Song.online('one', {
        'id': '1',
        'title': 'A',
        'artist': 'B',
        'isrc': 'C1',
        'duration': 55000,
      });
      final right = Song.online('two', {
        'id': '2',
        'title': 'A',
        'artist': 'B',
        'isrc': 'C2',
        'duration': 55000,
      });
      expect(sameRecording(left, right), isFalse);
      expect(sameRecording(s('aa'), s('bb', album: '现场')), isFalse);
    },
  );

  test(
    'stream quality survives playlist storage without sharing private URL IDs',
    () async {
      final db = Store.memory();
      addTearDown(db.close);
      final vault = <String, String>{};
      db.writePrivate = (key, value) async {
        vault[key] = value;
      };
      db.readPrivate = (key) async => vault[key];
      final song = Song.online('demo', {
        'id': 'https://origin.invalid/data?token=secret123',
        'title': 'Blue',
        'artist': 'River',
        'qualities': ['high', 'lossless', 'high'],
      }).withQuality('lossless');
      expect(song.qualities, ['high', 'lossless']);
      final journal = Journal(db, 'device');
      await journal.edit('create', list: 'p', name: 'List');
      await journal.addSongs('p', [song]);
      final restored = (await db.library()).single;
      expect(restored.quality, 'lossless');
      expect(await db.resolveSourceId(restored), contains('secret123'));
      expect(jsonEncode(await journal.page(0)), isNot(contains('secret123')));
      expect(
        jsonEncode(await db.rows('SELECT * FROM tracks')),
        isNot(contains('secret123')),
      );
      expect(
        publicTrackKey('p:example:sk_live_1112233'),
        startsWith('p:example:opaque.'),
      );
      expect(journal.playlists['p']!.entries.values.single, restored.key);
    },
  );

  test('legacy private keys retain file, history and secure playback identity after conversion', () async {
    final db = Store.memory();
    addTearDown(db.close);
    const id = 'https://music.invalid/audio?a=123456';
    final old = Song('p:example:$id', 'Old');
    await db.saveTrack(old);
    await db.customStatement('INSERT INTO files VALUES(?,?,?,?,?,?)', [
      '/a.mp3',
      '/',
      old.key,
      '1',
      null,
      null,
    ]);
    await db.recordPlay(old.key);
    final secrets = <String, String>{};
    db.writePrivate = (k, v) async {
      secrets[k] = v;
    };
    db.readPrivate = (k) async => secrets[k];
    await db.protectIdentifiers();
    await db.protectIdentifiers();
    final current = (await db.library()).single;
    expect(current.path, '/a.mp3');
    expect(current.key, publicTrackKey(old.key));
    expect(await db.resolveSourceId(current), id);
    expect(
      (await db.rows('SELECT * FROM history')).single['track'],
      current.key,
    );
    expect(await db.rows('PRAGMA foreign_key_check'), isEmpty);
  });

  test('smart rules, independent fixed snapshots and guarded undo', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final journal = Journal(db, 'one');
    final tools = CollectionTools(journal);
    final tracks = [
      Song('l:1', 'Blue', artist: 'River', added: 100000000),
      Song('l:2', 'Green', artist: 'Ocean', added: 100000000),
      Song('l:3', 'Sky', artist: 'River', added: 1),
    ];
    for (final song in tracks) {
      await db.saveTrack(song);
    }
    const rule = SmartRule(
      name: 'Recent',
      artist: 'river',
      liked: true,
      days: 1,
      minPlays: 3,
    );
    await tools.saveRule('1', rule);
    final fresh = CollectionTools(journal);
    await fresh.load();
    final picks = fresh.rules['1']!.select(
      tracks,
      {'l:1', 'l:3'},
      {'l:1': 3, 'l:2': 5, 'l:3': 7},
      today: 100000050,
    );
    expect(picks.single.key, 'l:1');
    final first = await tools.freeze('Fixed', picks);
    await tools.undoFreeze();
    expect(journal.playlists.containsKey(first), isFalse);
    final second = await tools.freeze('Fixed', tracks);
    await journal.edit('rename', list: second, name: 'Changed');
    await expectLater(tools.undoFreeze(), throwsStateError);
    expect(journal.playlists[second]!.entries.length, 3);
    expect((await db.library()).length, 3);
  });

  test('smart rules combine genre, years and folder', () {
    Song song(String id, String path, int? year, List<String> genres) =>
        Song('l:$id', id, path: path, meta: {'year': ?year, 'genres': genres});
    final songs = [
      song('a', '/m/Jazz/Old/a.flac', 1965, ['Jazz']),
      song('b', '/m/Jazz/b.flac', 1999, ['jazz', 'Fusion']),
      song('c', '/m/Jazzy/c.flac', 1980, ['Jazz']),
      song('d', r'C:\m\Jazz\d.mp3', 1975, ['Jazz']),
      song('e', '/m/Jazz/e.flac', null, ['Jazz']),
    ];
    List<String> pick(SmartRule rule) =>
        rule.select(songs, {}, {}).map((s) => s.title).toList();
    expect(pick(const SmartRule(name: 'x', genre: 'JAZZ')), [
      'a',
      'b',
      'c',
      'd',
      'e',
    ]);
    expect(pick(const SmartRule(name: 'x', yearFrom: 1970, yearTo: 1990)), [
      'c',
      'd',
    ]);
    expect(pick(const SmartRule(name: 'x', folder: '/m/Jazz')), [
      'a',
      'b',
      'e',
    ]);
    expect(pick(const SmartRule(name: 'x', folder: 'C:/m/Jazz')), ['d']);
    const all = SmartRule(
      name: 'x',
      genre: 'jazz',
      folder: '/m/Jazz',
      yearTo: 1970,
    );
    expect(pick(all), ['a']);
    expect(SmartRule.parse(all.data).data, all.data);
    // Older rules and bad values still load.
    expect(SmartRule.parse({'name': 'y', 'yearFrom': 'x'}).yearFrom, 0);
  });

  test('source replacement preserves order and can be reversed without leaking paths', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final journal = Journal(db, 'one');
    final tools = CollectionTools(journal);
    final tracks = [
      for (int i = 1; i <= 3; i++) Song('l:$i', 'Song $i', path: '/private/$i'),
    ];
    final replacement = Song(
      'p:other:track',
      'Song 2',
      meta: {'selectedQuality': 'high', 'secret': 'password'},
    );
    final map = {
      for (final s in [...tracks, replacement]) s.key: s,
    };
    final id = await tools.freeze('List', tracks);
    final item = journal.playlists[id]!.entries.keys.elementAt(1);
    await tools.rematch(id, item, 'l:2', replacement);
    expect(journal.playlists[id]!.entries.values, [
      'l:1',
      'p:other:track',
      'l:3',
    ]);
    final snapshot = await tools.export(journal.playlists[id]!, map);
    expect(snapshot, isNot(contains('/private')));
    expect(snapshot, isNot(contains('password')));
    final row = jsonDecode(snapshot)['tracks'][1];
    expect(row['original'], 'l:2');
    expect(row['quality'], 'high');
    final original = await tools.original(id, item, replacement.key);
    expect(original, 'l:2');
    await expectLater(
      tools.rematch(id, item, 'l:2', tracks[2]),
      throwsStateError,
    );
    await tools.rematch(
      id,
      item,
      replacement.key,
      map[original]!,
      restoring: true,
    );
    expect(journal.playlists[id]!.entries.values, ['l:1', 'l:2', 'l:3']);
    expect(await tools.original(id, item, 'l:2'), isNull);
  });

  test('duplicates prompt includes multiple paths for same key and never removes files', () async {
    final db = Store.memory();
    addTearDown(db.close);
    final journal = Journal(db, 'one');
    final song = Song('l:a', 'Track', artist: 'Someone', ms: 67000);
    await db.saveTrack(song);
    for (final path in ['a.mp3', 'copy.mp3']) {
      await db.customStatement('INSERT INTO files VALUES(?,?,?,?,?,?)', [
        path,
        'root',
        song.key,
        '1',
        null,
        null,
      ]);
    }
    final found = await CollectionTools(journal).duplicates(await db.library());
    expect(found.single.paths, ['a.mp3', 'copy.mp3']);
    expect((await db.rows('SELECT * FROM files')), hasLength(2));
  });

  test(
    'offline cold start and opt-out ignore all feedback and history',
    () async {
      final songs = List.generate(
        50,
        (i) => Song('l:$i', 'Song $i', artist: 'Artist ${i % 8}'),
      );
      final a = recommend(songs, {}, {}, personalize: false, seed: 42);
      final b = recommend(
        songs,
        {'l:3'},
        {'l:4': 60},
        personalize: false,
        seed: 42,
        fewer: {'artist 7'},
        avoid: {'l:1', 'l:2', 'l:4'},
      );
      expect(a, hasLength(24));
      expect(a, b);
      expect(a.every((v) => v.reason == Reason.shuffle), isTrue);
      final cold = recommend(songs, {}, {}, personalize: true, seed: 3);
      expect(cold, isNotEmpty);
      expect(cold.map((p) => p.song.key).toSet(), hasLength(cold.length));
      final db = Store.memory();
      addTearDown(db.close);
      final journal = Journal(db, 'one');
      await CollectionTools(journal).reduce(songs.first);
      final reboot = CollectionTools(journal);
      await reboot.load();
      expect(reboot.reduced, {'artist 0'});
    },
  );

  test(
    'lyrics choose explicit match, local lyrics, then cache. Offsets persist',
    () async {
      final db = Store.memory();
      addTearDown(db.close);
      final app = Workspace(db, Directory.systemTemp.path);
      app.plugins = Plugins(db, app.home, () {}, (_) {}, (_) {});
      final song = Song('l:song', 'Song');
      await db.saveTrack(song);
      await db.put('lyrics', song.key, {'lrc': '[00:01]cached'});
      expect((await app.fetchLyrics(song)).first.text, 'cached');
      await db.customStatement('INSERT INTO files VALUES(?,?,?,?,?,?)', [
        'f',
        'root',
        song.key,
        '1',
        null,
        '[00:01]local',
      ]);
      expect((await app.fetchLyrics(song)).first.text, 'local');
      await db.put('lyricBinding', song.key, {
        'lrc': '[00:01]manual\n[00:02]second',
        'translation': '[00:01]译文',
      });
      final lines = await app.fetchLyrics(song);
      expect(lines.first.translation, '译文');
      expect(Lyric.active(lines, 999), -1);
      expect(Lyric.active(lines, 1000), 0);
      expect(Lyric.active(lines, 2000), 1);
      expect(Lyric.active(lines, 1500 - 600), -1);
    },
  );

  test('per-source health isolates failures and scrubs diagnostics', () async {
    final h = SourceHealth();
    await h.measure('a', 'search', () async => 1);
    await expectLater(
      h.measure(
        'a',
        'search',
        () async => throw const HttpException('HTTP 403'),
      ),
      throwsA(isA<HttpException>()),
    );
    await h.measure('b', 'search', () async => 2);
    expect(h.entries['a']!.rate, .5);
    expect(h.entries['a']!.failure, 'HTTP 403');
    expect(h.entries['b']!.rate, 1);
    for (final raw in [
      'https://host/song?sig=TOP',
      'Authorization: Bearer TOP',
      'token=TOP',
      '{"secret":"TOP"}',
      'x-amz-signature=TOP',
    ]) {
      expect(scrub(raw), isNot(contains('TOP')));
    }
  });
}

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart' hide matches;
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/download/files.dart';
import 'package:omnimusic/core/library/scanner.dart';
import 'package:omnimusic/workspace.dart';

import 'dart:async';

import 'package:path/path.dart' as p;

Uint8List wavFixture() {
  final data = ByteData(8044);
  void text(int at, String value) =>
      data.buffer.asUint8List().setAll(at, value.codeUnits);
  text(0, 'RIFF');
  data.setUint32(4, 8036, Endian.little);
  text(8, 'WAVEfmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 8000, Endian.little);
  data.setUint32(28, 8000, Endian.little);
  data.setUint16(32, 1, Endian.little);
  data.setUint16(34, 8, Endian.little);
  text(36, 'data');
  data.setUint32(40, 8000, Endian.little);
  return data.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('source identity and metadata survive download import and scans of overlapping roots', () async {
    final home = await Directory.systemTemp.createTemp('omni-scanner-source-');
    final sub = await Directory(p.join(home.path, 'music')).create();
    final audio = await File('assets/studio/dawn.mp3')
        .copy(p.join(sub.path, 'song.mp3'));
    final db = Store.memory();
    addTearDown(db.close);
    final song = Song.online('example', {
      'id': '123',
      'title': 'Online title',
      'artist': 'Artist',
      'qualities': ['lossless'],
      'mid': 'song-123',
      'cover': 'https://example.test/cover.jpg',
    }).withQuality('lossless');
    await db.saveTrack(song);
    final scanner = Scanner(db, p.join(home.path, 'covers'));
    await scanner.scan(
      sub.path,
      files: [audio.path],
      sourceKey: song.key,
      incremental: true,
    );
    await Future.wait([scanner.scan(home.path), scanner.scan(sub.path)]);
    final rows = await db.rows('SELECT track FROM files WHERE path=?', [
      audio.path,
    ]);
    expect(rows.single['track'], song.key);
    final stored = (await db.library()).singleWhere(
      (entry) => entry.key == song.key,
    );
    expect(stored.meta['selectedQuality'], 'lossless');
    expect(stored.meta['sourceFields']['mid'], 'song-123');
    expect(stored.meta['image'], 'https://example.test/cover.jpg');
    await scanner.scan(
      home.path,
      files: [audio.path],
      sourceKey: 'p:example:other',
      incremental: true,
    );
    expect(
      (await db.rows('SELECT track FROM files WHERE path=?', [
        audio.path,
      ])).single['track'],
      'p:example:other',
    );
  });

  test('mixed real MP3 and WAV scan isolates corrupt files and prefers embedded lyrics', () async {
    final root = await Directory.systemTemp.createTemp('omni-scanner-formats-');
    final dir = await Directory(p.join(root.path, 'music')).create();
    final mp3 = await File('assets/studio/dawn.mp3')
        .copy(p.join(dir.path, 'real.mp3'));
    await writeTags(mp3.path, {}, null, '[00:01.00]Embedded lyric');
    await File(p.join(dir.path, 'real.lrc'))
        .writeAsString('[00:01.00]Local lyric');
    await File(p.join(dir.path, 'audio.wav')).writeAsBytes(wavFixture());
    await File(p.join(dir.path, 'broken.opus'))
        .writeAsBytes(utf8.encode('not audio'));
    await File(p.join(dir.path, 'broken.aac'))
        .writeAsBytes(utf8.encode('not audio'));
    final db = Store.memory();
    addTearDown(db.close);
    final scanner = Scanner(db, p.join(root.path, 'covers'));
    final result = await scanner.scan(dir.path);
    expect(result.total, 4);
    expect(result.failed, 2);
    expect(result.changed, hasLength(2));
    expect(
      (await db.rows('SELECT lyrics FROM files WHERE path=?', [
        mp3.path,
      ])).single['lyrics'],
      '[00:01.00]Embedded lyric',
    );
    expect((await scanner.scan(dir.path)).changed, isEmpty);
  });

  test(
    'tag update round trips a real MP3 without replacing its audio file',
    () async {
      final root = await Directory.systemTemp.createTemp('omni-scanner-tags-');
      final target = await File('assets/studio/dawn.mp3')
          .copy(p.join(root.path, 'tagged.mp3'));
      await writeTags(
        target.path,
        {'title': 'New title', 'artist': 'New artist', 'album': 'New album'},
        null,
        null,
      );
      final db = Store.memory();
      addTearDown(db.close);
      final result = await Scanner(
        db,
        p.join(root.path, 'covers'),
      ).scan(root.path);
      expect(result.failed, 0);
      final song = (await db.library()).single;
      expect(
        [song.title, song.artist, song.album],
        ['New title', 'New artist', 'New album'],
      );
      expect(await target.length(), greaterThan(1000));
    },
  );

  test('failed tag update preserves the downloaded bytes', () async {
    final root = await Directory.systemTemp.createTemp(
      'omni-scanner-tag-failure-',
    );
    final target = await File('assets/studio/dawn.mp3')
        .copy(p.join(root.path, 'original.mp3'));
    final before = await target.readAsBytes();
    await expectLater(
      writeTags(target.path, {'title': 42}, null, null),
      throwsA(anything),
    );
    expect(await target.readAsBytes(), orderedEquals(before));
  });

  test(
    'foreground import observes three new tracks within 30 seconds',
    () async {
      final root = await Directory.systemTemp.createTemp('omni-watch-');
      final songs = await Directory(p.join(root.path, 'music')).create();
      final db = Store.memory();
      final app = Workspace(db, root.path);
      app.settings['roots'] = [songs.path];
      app.scanner = Scanner(db, p.join(root.path, 'covers'));
      final seen = Completer<void>();
      final ready = Completer<void>();
      app.addListener(() {
        if (!app.scanning && !ready.isCompleted) ready.complete();
        if (app.local.length == 3 && !seen.isCompleted) seen.complete();
      });
      addTearDown(() async {
        app.foreground(false);
        for (final listener in app.watchers.values) {
          await listener.cancel();
        }
        await db.close();
      });
      app.foreground(true);
      await ready.future.timeout(const Duration(seconds: 8));
      for (final id in ['one', 'two', 'three']) {
        await File(p.join(songs.path, '$id.wav')).writeAsBytes(wavFixture());
      }
      await seen.future.timeout(const Duration(seconds: 30));
      expect(
        app.local.map((s) => s.title),
        unorderedEquals(['one', 'two', 'three']),
      );
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );
  test('paired file metadata cannot replace the requested track', () async {
    final root = await Directory.systemTemp.createTemp('omni-requested-');
    final file = await File(p.join(root.path, 'Duplicate (1).wav'))
        .writeAsBytes(wavFixture());
    final db = Store.memory();
    addTearDown(db.close);
    final original = Song(
      'l:retained',
      'Original',
      artist: 'Known artist',
      album: 'Volume',
    );
    await db.saveTrack(original);
    final scanner = Scanner(db, p.join(root.path, 'covers'));
    await scanner.scan(
      root.path,
      files: [file.path],
      sourceKey: original.key,
      preserveIdentity: true,
      incremental: true,
    );
    await File(p.setExtension(file.path, '.lrc')).writeAsString('[00:01]New');
    await scanner.scan(root.path);
    final imported = (await db.library()).single;
    expect(imported.title, original.title);
    expect(imported.artist, original.artist);
    expect(imported.key, original.key);
    expect(imported.path, file.path);
  });
  test(
    'malformed nested FLAC image lengths rejected before allocation',
    () async {
      final dir = await Directory.systemTemp.createTemp('omni-picture-');
      final db = Store.memory();
      addTearDown(db.close);
      final raw = <int>[
        ...ascii.encode('fLaC'),
        0,
        0,
        0,
        34,
        ...Uint8List(34),
        0x86,
        0,
        0,
        32,
        ...Uint8List(28),
        255,
        255,
        255,
        255,
        0,
      ];
      await File(p.join(dir.path, 'truncated.flac')).writeAsBytes(raw);
      final result = await Scanner(
        db,
        p.join(dir.path, 'covers'),
      ).scan(dir.path);
      expect(result.failed, 1);
      expect(await db.library(), isEmpty);
    },
  );
  test(
    'scan reports read and batch write progress without exposing paths',
    () async {
      final root = await Directory.systemTemp.createTemp('omni-scan-signals-');
      final wav = wavFixture();
      for (int i = 0; i < 201; i++) {
        await File(p.join(root.path, 'sample-$i.wav')).writeAsBytes(wav);
      }
      final updates = <ScanProgress>[];
      final db = Store.memory();
      addTearDown(db.close);
      final result = await Scanner(
        db,
        p.join(root.path, 'covers'),
      ).scan(root.path, onProgress: updates.add);
      expect(result.failed, 0);
      expect(updates.where((e) => !e.saving).last.processed, 201);
      expect(updates.where((e) => e.saving).map((e) => e.processed), [
        192,
        201,
      ]);
      expect(updates.every((e) => e.total == 201), isTrue);
    },
  );

  test(
    'paged library keeps insertion order, pinyin search and detailed metadata',
    () async {
      final db = Store.memory();
      addTearDown(db.close);
      await db.batch((batch) {
        for (var i = 0; i < 770; i++) {
          batch.customStatement('INSERT INTO tracks VALUES(?,?,?,?,?,?,?)', [
            'l:$i',
            '曲名 $i',
            '演奏家',
            '专辑',
            1000 + i,
            i % 3,
            jsonEncode({
              'initials': 'qm yzj zj',
              'track': i,
              'format': 'flac',
              'bitrate': 96000,
            }),
          ]);
        }
      });
      final songs = await db.library();
      expect(songs.length, 770);
      expect(songs.take(3).map((s) => s.key), ['l:2', 'l:5', 'l:8']);
      expect(songs.last.key, 'l:768');
      expect(songs.every((s) => matches(s, 'yzj')), isTrue);
      final selected = songs.singleWhere((s) => s.key == 'l:513');
      expect(selected.meta['track'], 513);
      expect(selected.meta['bitrate'], 96000);
      expect(selected.withQuality('lossless').meta['format'], 'flac');
    },
  );

  test(
    'metadata reuse preserves sizes, initials, nested fields and old records',
    () async {
      final db = Store.memory();
      addTearDown(db.close);
      final entries = <String, Json>{
        for (int i = 0; i < 600; i++)
          'l:$i': {
            'initials': 'cqyh$i',
            'size': 4294967296 + i,
            'artistInfo': {
              'name': '艺人',
              'aliases': ['Live'],
            },
            'format': 'flac',
          },
        'l:old': {'initials': 'before', 'size': null, 'extra': true},
        'l:missing': {'format': 'wav'},
        'l:zero': {'initials': '', 'size': 0},
        'l:legacy': {'size': '0021', 'initials': 'old'},
        'p:source:one': {
          'initials': 'remote',
          'size': 17,
          'selectedQuality': 'hi',
        },
      };
      await db.batch((batch) {
        for (final e in entries.entries) {
          batch.customStatement('INSERT INTO tracks VALUES(?,?,?,?,?,?,?)', [
            e.key,
            e.key,
            '',
            '',
            0,
            1,
            jsonEncode(e.value),
          ]);
        }
      });
      final songs = {for (final s in await db.library()) s.key: s};
      expect(songs.length, entries.length);
      for (final e in entries.entries) {
        final song = songs[e.key]!;
        expect(song.searchInitials, e.value['initials'] ?? '');
        expect(song.meta, e.value);
      }
      songs['l:0']!.meta['artistInfo']['aliases'].add('Local');
      expect(songs['l:1']!.meta['artistInfo']['aliases'], ['Live']);
      expect(songs['p:source:one']!.quality, 'hi');
      final source = await db.rows('SELECT meta FROM tracks WHERE key=?', [
        'l:0',
      ]);
      expect(jsonDecode(source.single['meta']), entries['l:0']);
    },
  );

  test('portable filenames avoid reserved names and retain extensions', () {
    expect(cleanName('CON.mp3'), '_CON.mp3');
    expect(cleanName('a/b?.mp3 '), 'a_b_.mp3');
    final long = cleanName('${'音' * 200}.flac');
    expect(long.endsWith('.flac'), isTrue);
    expect(utf8.encode(long).length, lessThanOrEqualTo(220));
  });
}

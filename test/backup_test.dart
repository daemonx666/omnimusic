import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:omnimusic/core/db/aliases.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/library/backup.dart';
import 'package:omnimusic/core/library/collection.dart';
import 'package:omnimusic/core/plugins/plugins.dart';
import 'package:omnimusic/core/player/deck.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/workspace.dart';

class _BrokenStore extends Store {
  _BrokenStore() : super.memory();
  bool fail = false;
  @override
  Future<void> put(String bucket, String id, Object data) {
    // Fails near the end, after playlists and likes were written.
    if (fail && bucket == 'app' && id == 'fewer') {
      throw const FileSystemException('Disk full');
    }
    return super.put(bucket, id, data);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async => root = await Directory.systemTemp.createTemp('omni-bak-'));
  tearDown(() => root.delete(recursive: true));

  Song song(String id) =>
      Song('l:$id', 'Title $id', artist: 'Artist', album: 'Album', ms: 1000);

  Future<Workspace> device(String name, {Store? store}) async {
    final db = store ?? Store.memory();
    final home = await Directory('${root.path}/$name').create();
    final app = Workspace(db, home.path);
    app
      ..plugins = Plugins(db, home.path, () {}, (_) {}, (_) {})
      ..deck = Deck(db, localFile, (_) {})
      ..journal = Journal(db, name);
    app.settings.addAll({'language': 'zh', 'folder': home.path});
    await app.journal.load();
    await app.collections.load();
    addTearDown(() async {
      await app.plugins.close();
      await db.close();
    });
    return app;
  }

  Future<String> list(Workspace app, String name, List<Song> songs) async {
    final id = '$name-id';
    for (final s in songs) {
      await app.db.saveTrack(s);
    }
    await app.journal.edit('create', list: id, name: name);
    await app.journal.addSongs(id, songs);
    return id;
  }

  Future<Workspace> filled() async {
    final app = await device('old');
    await list(app, '旅行', [song('a'), song('b'), song('a')]);
    await app.journal.toggleLikes([song('b')]);
    await app.db.customStatement(
      "INSERT INTO history(track,played,plays) VALUES('l:a',500,7)",
    );
    await app.collections.saveRule('rule', const SmartRule(name: '常听'));
    await app.db.put('lyricBinding', 'l:a', {'lrc': '[00:01]Bound'});
    await app.db.put('lyricTiming', 'l:a', {'ms': -300});
    await app.db.put('gain', 'l:a', {'db': -2.5});
    await app.db.put('looks', 'look', {
      'name': '夜',
      'style': {'layout': 'portraitLyrics'},
    });
    await app.db.put(TrackAliases.bucket, 'l:new', {'key': 'l:a'});
    // None of these may leave the device.
    await app.db.put('servers', 'nas', {'token': 'SECRET-TOKEN'});
    await app.db.put('storage', 'plugin', {'cookie': 'SECRET-COOKIE'});
    await app.db.put('peers', 'phone', {'key': 'SECRET-PEER'});
    app.settings.addAll({
      'playerStyle': {'layout': 'portraitLyrics'},
      'parallel': 2,
      'device': 'SECRET-DEVICE',
      'previousDownloadFolder': '/SECRET/path',
    });
    return app;
  }

  test(
    'a backup restores everything on a new device, without secrets',
    () async {
      final app = await filled();
      final picture = File('${root.path}/p.png')
        ..writeAsBytesSync(img.encodePng(img.Image(width: 40, height: 60)));
      await app.saveBackdrop(await app.importBackdrop(picture.path));
      final bytes = await app.createBackup();
      final plain = [
        for (final f in ZipDecoder().decodeBytes(bytes).files)
          latin1.decode(f.content),
      ].join();
      expect(plain, isNot(contains('SECRET')));

      final backup = LibraryBackup.read(bytes);
      final next = await device('new');
      final plan = next.planRestore(backup, RestoreMode.merge);
      expect((plan.newLists, plan.addedLikes, plan.history), (1, 1, 1));
      expect(plan.missing, {'l:a', 'l:b'});
      await next.restoreBackup(backup, RestoreMode.merge, withSettings: true);
      final mix = next.journal.playlists.values.single;
      expect(mix.name, '旅行');
      expect(mix.entries.values, ['l:a', 'l:b', 'l:a']);
      expect(next.journal.likes, {'l:b'});
      expect(next.collections.rules['rule']!.name, '常听');
      expect(next.deck.counts['l:a'], 7);
      expect((await next.db.read('lyricTiming', 'l:a'))['ms'], -300);
      expect((await next.db.read('gain', 'l:a'))['db'], -2.5);
      expect(next.looks['look']!.name, '夜');
      expect(next.playerStyle, {'layout': 'portraitLyrics'});
      expect(next.settings['parallel'], 2);
      expect(next.backdropImage, isNotNull);
      expect(await File(next.backdropImage!).exists(), isTrue);

      // Doing it twice changes nothing.
      final again = next.planRestore(backup, RestoreMode.merge);
      expect((again.newLists, again.changedLists, again.addedLikes), (0, 0, 0));
      await next.restoreBackup(backup, RestoreMode.merge, withSettings: false);
      expect(next.journal.playlists.values.single.entries, hasLength(3));
      expect(next.deck.counts['l:a'], 7);
    },
  );

  test('merge keeps current items and replace removes them', () async {
    final backup = LibraryBackup.read(await (await filled()).createBackup());
    for (final mode in RestoreMode.values) {
      final app = await device('target-${mode.name}');
      await list(app, '本机', [song('c')]);
      await app.journal.toggleLikes([song('c')]);
      await app.db.put('gain', 'l:c', {'db': 1});
      final plan = app.planRestore(backup, mode);
      await app.restoreBackup(backup, mode, withSettings: false);
      final replace = mode == RestoreMode.replace;
      expect(plan.removedLists, replace ? 1 : 0);
      expect(plan.removedLikes, replace ? 1 : 0);
      expect(app.journal.playlists.values.map((m) => m.name).toSet(), {
        '旅行',
        if (!replace) '本机',
      });
      expect(app.journal.likes, {'l:b', if (!replace) 'l:c'});
      expect((await app.db.read('gain', 'l:c')).isEmpty, replace);
      expect(app.settings.containsKey('playerStyle'), isFalse);
    }
  });

  test('a playlist deleted after the backup returns', () async {
    final app = await filled();
    final backup = LibraryBackup.read(await app.createBackup());
    await app.journal.edit('delete', list: '旅行-id');
    expect(app.journal.playlists, isEmpty);
    await app.restoreBackup(backup, RestoreMode.merge, withSettings: false);
    expect(app.journal.playlists.values.single.name, '旅行');
    expect(app.journal.playlists.values.single.entries, hasLength(3));
  });

  test('a failed restore leaves the library as it was', () async {
    final backup = LibraryBackup.read(await (await filled()).createBackup());
    final store = _BrokenStore();
    final app = await device('broken', store: store);
    await list(app, '本机', [song('c')]);
    store.fail = true;
    await expectLater(
      app.restoreBackup(backup, RestoreMode.replace, withSettings: true),
      throwsA(isA<FileSystemException>()),
    );
    store.fail = false;
    expect(app.journal.playlists.values.single.name, '本机');
    expect(app.journal.likes, isEmpty);
    expect(await store.rows('SELECT * FROM history'), isEmpty);
    expect(app.settings.containsKey('playerStyle'), isFalse);
    final fresh = Journal(store, 'check');
    await fresh.load();
    expect(fresh.playlists.values.single.name, '本机');
  });

  test('damaged, foreign and tampered files are rejected', () async {
    final bytes = await (await filled()).createBackup();
    final data = jsonDecode(
      utf8.decode(ZipDecoder().decodeBytes(bytes).files.single.content),
    ) as Map<String, dynamic>;
    Uint8List pack(Map<String, dynamic> body) {
      final text = utf8.encode(jsonEncode(body));
      return Uint8List.fromList(
        ZipEncoder().encode(
          Archive()..addFile(ArchiveFile('backup.json', text.length, text)),
        ),
      );
    }

    Matcher fails(String message) => throwsA(
      isA<FormatException>().having((e) => e.message, 'message', message),
    );
    expect(LibraryBackup.read(pack(data)).lists, hasLength(1));
    expect(
      () => LibraryBackup.read(Uint8List.fromList([1, 2, 3])),
      fails('Backup archive'),
    );
    expect(
      () =>
          LibraryBackup.read(pack({...data, 'format': 'omnimusic.backup.v9'})),
      fails('Backup version'),
    );
    for (final change in <Map<String, dynamic>>[
      {'playlists': null},
      {
        'likes': ['l:unknown'],
      },
      {
        'settings': {'device': 'x'},
      },
      {
        'settings': {'parallel': 'many'},
      },
      {
        'settings': {
          'backdrop': {'file': '../../etc/passwd'},
        },
      },
      {
        'lyricTiming': {
          'l:a': {'ms': 'soon'},
        },
      },
      {
        'aliases': {
          'l:x': {'key': 'p:plugin:1'},
        },
      },
    ]) {
      expect(
        () => LibraryBackup.read(pack({...data, ...change})),
        fails('Backup contents'),
        reason: '$change',
      );
    }
  });
}

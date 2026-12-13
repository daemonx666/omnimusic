import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/library/lyrics.dart';
import 'package:omnimusic/core/library/scanner.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/identity.dart';
import 'package:omnimusic/core/transfer/lan.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'normalized local identity, Chinese initials and translated timestamps',
    () {
      expect(
        trackKey(' A  B ', 'X', 'Y', 2000),
        trackKey('a b', 'x', 'y', 2200),
      );
      expect(initials('音乐'), startsWith('y'));
      final lines = Lyric.parse({
        'lrc': '[00:01.20][00:09.345]song',
        'translation': '[00:01.2]歌',
      });
      expect(lines.map((l) => l.ms), [1200, 9345]);
      expect(lines.first.translation, '歌');
      expect(
        Lyric.parse({
          'lines': [
            {
              'start': 1,
              'words': [
                {'text': 'word'},
              ],
            },
          ],
        }).single.text,
        'word',
      );
    },
  );
  test(
    'WAV import and LRC, unchanged scan, missing folder preserves mapping',
    () async {
      final root = Directory.systemTemp.createTempSync('omni-scan');
      final dir = Directory(p.join(root.path, 'music'))..createSync();
      final music = File(p.join(dir.path, 'test.wav'));
      final bytes = ByteData(8044);
      void ascii(int start, String key) =>
          bytes.buffer.asUint8List().setAll(start, key.codeUnits);
      ascii(0, 'RIFF');
      bytes.setUint32(4, 8036, Endian.little);
      ascii(8, 'WAVEfmt ');
      bytes.setUint32(16, 16, Endian.little);
      bytes.setUint16(20, 1, Endian.little);
      bytes.setUint16(22, 1, Endian.little);
      bytes.setUint32(24, 8000, Endian.little);
      bytes.setUint32(28, 8000, Endian.little);
      bytes.setUint16(32, 1, Endian.little);
      bytes.setUint16(34, 8, Endian.little);
      ascii(36, 'data');
      bytes.setUint32(40, 8000, Endian.little);
      music.writeAsBytesSync(bytes.buffer.asUint8List());
      File(p.join(dir.path, 'test.lrc')).writeAsStringSync('[00:01]A');
      final db = Store.memory();
      addTearDown(db.close);
      final scanner = Scanner(db, root.path);
      expect((await scanner.scan(dir.path)).changed, hasLength(1));
      expect((await scanner.scan(dir.path)).changed, isEmpty);
      expect(
        (await db.rows('SELECT lyrics FROM files')).single['lyrics'],
        '[00:01]A',
      );
      dir.renameSync(p.join(root.path, 'moved'));
      await expectLater(
        scanner.scan(dir.path),
        throwsA(isA<FileSystemException>()),
      );
      expect((await db.library()).single.path, music.path);
    },
  );
  test('reopen persists queue and track', () async {
    final file = File(
      '${Directory.systemTemp.createTempSync('omni-db').path}/test.sqlite',
    );
    final db = Store(file);
    await db.put('app', 'playback', {
      'queue': ['l:a'],
      'position': 700,
    });
    await db.saveTrack(Song('l:a', 'song'));
    await db.close();
    final again = Store(file);
    addTearDown(again.close);
    expect((await again.read('app', 'playback'))['position'], 700);
    expect((await again.library()).single.title, 'song');
  });
  test(
    'concurrent adds, idempotent replay, permanent tombstone and rollback',
    () async {
      final a = Journal(Store.memory(), 'a'), b = Journal(Store.memory(), 'b');
      addTearDown(a.db.close);
      addTearDown(b.db.close);
      await a.edit('create', list: 'set', name: 'mix');
      await b.merge((await a.page(0))['ops']);
      await a.edit('add', list: 'set', song: Song('l:a', 'A'));
      await b.edit('add', list: 'set', song: Song('l:b', 'B'));
      await a.merge((await b.page(0))['ops']);
      await a.merge((await b.page(0))['ops']);
      await b.merge((await a.page(0))['ops']);
      expect(
        a.playlists['set']!.entries.values,
        b.playlists['set']!.entries.values,
      );
      expect(a.playlists['set']!.entries.length, 2);
      await b.edit('delete', list: 'set');
      await a.edit('rename', list: 'set', name: 'old');
      await a.merge((await b.page(0))['ops']);
      expect(a.playlists, isEmpty);
      final before = await a.page(0);
      await expectLater(
        a.merge([
          {'type': 'bad'},
        ]),
        throwsFormatException,
      );
      expect(await a.page(0), before);
    },
  );
  test('loopback HTTPS pairing, wrong code, sync, revoked access', () async {
    Lan device(String name) {
      final db = Store.memory();
      final server = Lan(
        db,
        Journal(db, name),
        {
          'alias': name,
          'folder': Directory.systemTemp.createTempSync('omni-in').path,
        },
        () {},
        (_) {},
        (_, _, _) async => true,
        (_, _) async {},
        () async {},
      );
      addTearDown(() async {
        await server.stop();
        await db.close();
      });
      server.checkCapacity = (dir, bytes) async {};
      return server;
    }

    final a = device('A'), b = device('B');
    await a.start(loopback: true);
    await b.start(loopback: true);
    await a.probe('127.0.0.1', tcp: b.listeningPort);
    final peer = a.peers[b.pin]!;
    expect(peer.tcp, b.listeningPort);
    expect(peer.name, 'B');
    final anonymous = HttpClient(context: a.identity.context)
      ..badCertificateCallback = (cert, host, tcp) =>
          host == '127.0.0.1' &&
          tcp == b.listeningPort &&
          fingerprint(cert.der) == b.pin;
    addTearDown(() => anonymous.close(force: true));
    for (final verb in ['GET', 'POST']) {
      final req = await anonymous.openUrl(
        verb,
        Uri.https('127.0.0.1:${b.listeningPort}', '$syncApi/sync/ops'),
      );
      req.headers.set('x-omni-id', a.pin);
      final denied = await req.close();
      expect(denied.statusCode, HttpStatus.forbidden);
      await denied.drain<void>();
    }
    b.newCode();
    await expectLater(a.pair(peer, 'bad'), throwsA(isA<HttpException>()));
    await a.journal.edit('like', song: Song('l:1', 'Song'));
    await a.pair(peer, b.code);
    expect(b.journal.likes, contains('l:1'));
    final sample = File('${a.settings['folder']}/clip.mp3')
      ..writeAsBytesSync([5, 4, 3, 2, 1]);
    await a.send(peer, [sample, sample]);
    final files = Directory(b.settings['folder'])
        .listSync()
        .whereType<File>()
        .toList();
    expect(files, hasLength(2));
    for (final file in files) {
      expect(file.readAsBytesSync(), sample.readAsBytesSync());
    }
    await b.forget(a.pin);
    await expectLater(
      a.sync(peer),
      throwsA(
        isA<HttpException>().having(
          (e) => e.message,
          'revoked',
          endsWith('HTTP 403'),
        ),
      ),
    );
  });
}

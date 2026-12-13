import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/lan.dart';

void main() {
  test(
    'missing track request binds one import to the requested identity',
    () async {
      final root = await Directory.systemTemp.createTemp('omni-fetch-');
      final left = Directory('${root.path}/left')..createSync();
      final right = Directory('${root.path}/right')..createSync();
      final imported = Completer<(String, String?)>();
      Lan device(
        String name,
        Directory folder,
        Future<void> Function(String, String?) onImport,
      ) {
        final db = Store.memory();
        final lan = Lan(
          db,
          Journal(db, name),
          {'alias': name, 'folder': folder.path},
          () {},
          (_) {},
          (_, _, _) async => true,
          onImport,
          () async {},
        );
        lan.checkCapacity = (_, _) async {};
        addTearDown(() async {
          await lan.stop();
          await db.close();
        });
        return lan;
      }

      final a = device('requester', left, (path, key) async {
        imported.complete((path, key));
      });
      final b = device('owner', right, (_, _) async {});
      final song = Song('l:missing', 'Original');
      await a.db.saveTrack(song);
      await b.db.saveTrack(song);
      final file = File('${right.path}/untagged.mp3')
        ..writeAsBytesSync([1, 2, 3, 4]);
      await b.db.customStatement('INSERT INTO files VALUES(?,?,?,?,?,?)', [
        file.path,
        right.path,
        song.key,
        'stamp',
        null,
        null,
      ]);
      await File('${left.path}/untagged.mp3').writeAsBytes([9]);
      await a.start(loopback: true);
      await b.start(loopback: true);
      await a.probe('127.0.0.1', tcp: b.listeningPort);
      final peer = a.peers[b.pin]!;
      b.newCode();
      await a.pair(peer, b.code);
      await a.requestTrack(peer, song.key);
      final result = await imported.future.timeout(const Duration(seconds: 10));
      expect(result.$2, song.key);
      expect(result.$1, endsWith('untagged (1).mp3'));
      expect(await File(result.$1).readAsBytes(), [1, 2, 3, 4]);
      expect(await File('${left.path}/untagged.mp3').readAsBytes(), [9]);
    },
  );

  test(
    'unpair during source confirmation prevents missing track send',
    () async {
      final root = await Directory.systemTemp.createTemp('omni-fetch-confirm-');
      final reached = Completer<void>(), decision = Completer<bool>();
      final aDb = Store.memory(), bDb = Store.memory();
      final a = Lan(
        aDb,
        Journal(aDb, 'a'),
        {'alias': 'a', 'folder': root.path},
        () {},
        (_) {},
        (_, _, _) async => true,
        (_, _) async {},
        () async {},
      );
      final b = Lan(
        bDb,
        Journal(bDb, 'b'),
        {'alias': 'b', 'folder': root.path},
        () {},
        (_) {},
        (_, _, _) {
          reached.complete();
          return decision.future;
        },
        (_, _) async {},
        () async {},
      );
      a.checkCapacity = b.checkCapacity = (_, _) async {};
      addTearDown(() async {
        await a.stop();
        await b.stop();
        await aDb.close();
        await bDb.close();
      });
      final song = Song('l:missing', 'Song');
      await aDb.saveTrack(song);
      await bDb.saveTrack(song);
      final file = File('${root.path}/song.mp3')..writeAsBytesSync([1, 2, 3]);
      await bDb.customStatement('INSERT INTO files VALUES(?,?,?,?,?,?)', [
        file.path,
        root.path,
        song.key,
        'stamp',
        null,
        null,
      ]);
      await a.start(loopback: true);
      await b.start(loopback: true);
      await a.probe('127.0.0.1', tcp: b.listeningPort);
      b.newCode();
      final peer = a.peers[b.pin]!;
      await a.pair(peer, b.code);
      final request = a.requestTrack(peer, song.key);
      await reached.future.timeout(const Duration(seconds: 5));
      await b.forget(a.pin);
      decision.complete(true);
      await expectLater(request, throwsA(isA<HttpException>()));
      expect(b.transfers, isEmpty);
    },
  );

  test('unpair terminates an active authenticated upload', () async {
    final root = await Directory.systemTemp.createTemp('omni-upload-revoke-');
    final started = Completer<void>();
    final aDb = Store.memory(), bDb = Store.memory();
    var imported = false;
    final a = Lan(
      aDb,
      Journal(aDb, 'a'),
      {'alias': 'a', 'folder': root.path},
      () {},
      (_) {},
      (_, _, _) async => true,
      (_, _) async {},
      () async {},
    );
    late Lan b;
    b = Lan(
      bDb,
      Journal(bDb, 'b'),
      {'alias': 'b', 'folder': root.path},
      () {
        if (b.transfers.isNotEmpty && !started.isCompleted) started.complete();
      },
      (_) {},
      (_, _, _) async => true,
      (_, _) async {
        imported = true;
      },
      () async {},
    );
    a.checkCapacity = b.checkCapacity = (_, _) async {};
    addTearDown(() async {
      await a.stop();
      await b.stop();
      await aDb.close();
      await bDb.close();
    });
    await a.start(loopback: true);
    await b.start(loopback: true);
    await a.probe('127.0.0.1', tcp: b.listeningPort);
    b.newCode();
    await a.pair(a.peers[b.pin]!, b.code);
    final client = HttpClient()..badCertificateCallback = (_, _, _) => true;
    addTearDown(() => client.close(force: true));
    Future<HttpClientRequest> post(String path) async {
      final req = await client.postUrl(
        Uri.parse('https://127.0.0.1:${b.listeningPort}$path'),
      );
      req.headers.set('x-omni-id', a.pin);
      req.headers.set('x-omni-secret', a.pairs[b.pin]!['secret']);
      return req;
    }

    final forged = await post('$localApi/prepare-upload');
    forged.headers.contentType = ContentType.json;
    forged.write(
      jsonEncode({
        'info': a.info,
        'omniRequest': 'unrequested',
        'files': {
          'file': {
            'fileName': 'song.mp3',
            'size': 3,
            'id': 'file',
            'fileType': 'audio/mp3',
          },
        },
      }),
    );
    final rejected = await forged.close();
    expect(rejected.statusCode, 403);
    await rejected.drain<void>();
    final prepare = await post('$localApi/prepare-upload');
    prepare.headers.contentType = ContentType.json;
    prepare.write(
      jsonEncode({
        'info': a.info,
        'files': {
          'file': {
            'fileName': 'song.mp3',
            'size': 100000,
            'id': 'file',
            'fileType': 'audio/mp3',
          },
        },
      }),
    );
    final response = await prepare.close();
    final session = jsonDecode(await utf8.decoder.bind(response).join()) as Map;
    final query = Uri(
      queryParameters: {
        'sessionId': session['sessionId'] as String,
        'fileId': 'file',
        'token': session['files']['file'] as String,
      },
    ).query;
    final upload = await post('$localApi/upload?$query');
    upload.contentLength = 100000;
    upload.add(List.filled(1024, 1));
    await upload.flush();
    await started.future.timeout(const Duration(seconds: 5));
    await b.forget(a.pin);
    try {
      await upload.close().timeout(const Duration(seconds: 5));
    } catch (_) {}
    expect(imported, isFalse);
    expect(b.transfers.values.every((p) => p.cancelled), isTrue);
  });
}

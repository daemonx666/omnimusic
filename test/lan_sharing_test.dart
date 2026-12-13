import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/lan.dart';

void main() {
  test(
    'paired libraries require authorization, support ranges and revoke access',
    () async {
      Lan device(String name) {
        final db = Store.memory();
        final lan = Lan(
          db,
          Journal(db, name),
          {
            'alias': name,
            'folder': Directory.systemTemp.createTempSync('omni-lan-').path,
          },
          () {},
          (_) {},
          (_, _, _) async => true,
          (_, _) async {},
          () async {},
        );
        addTearDown(() async {
          await lan.stop();
          await db.close();
        });
        return lan;
      }

      final a = device('A'), b = device('B');
      await a.start(loopback: true);
      await b.start(loopback: true);
      await a.probe('127.0.0.1', tcp: b.listeningPort);
      final peer = a.peers[b.pin]!;
      b.newCode();
      await a.pair(peer, b.code);
      final root = Directory(b.settings['folder']);
      final file = File('${root.path}/song.mp3');
      await file.writeAsBytes(List.generate(32, (i) => i));
      final song = Song('l:test', 'Test', artist: 'Artist');
      await b.db.saveTrack(song);
      await b.db.customStatement('INSERT INTO files VALUES(?,?,?,?,?,?)', [
        file.path,
        root.path,
        song.key,
        '1',
        null,
        null,
      ]);
      final outside = Directory.systemTemp.createTempSync('omni-outside-');
      final hidden = File('${outside.path}/hidden.mp3');
      await hidden.writeAsBytes([1, 2, 3]);
      final link = Link('${root.path}/hidden.mp3');
      await link.create(hidden.path);
      final hiddenSong = Song('l:hidden', 'Hidden');
      await b.db.saveTrack(hiddenSong);
      await b.db.customStatement('INSERT INTO files VALUES(?,?,?,?,?,?)', [
        link.path,
        root.path,
        hiddenSong.key,
        '1',
        null,
        null,
      ]);
      await b.setShareRoots([root.path]);
      await expectLater(a.sharedSongs(peer), throwsA(isA<HttpException>()));
      await b.setSharePeer(a.pin, true);
      final tracks = await a.sharedSongs(peer);
      expect(tracks.map((s) => s.title), ['Test']);
      final withdrawn = <String>[];
      a.onShareRevoked = (id) async {
        withdrawn.add(id);
      };
      final url = await a.streamShared(tracks.single);
      final peerClient = HttpClient(context: a.identity.context)
        ..badCertificateCallback = (cert, host, port) =>
            host == '127.0.0.1' &&
            (port == a.listeningPort || port == b.listeningPort);
      addTearDown(() => peerClient.close(force: true));
      final query = await peerClient.getUrl(
        Uri.https('127.0.0.1:${b.listeningPort}', '$syncApi/info'),
      );
      query.headers.set('x-omni-id', a.pin);
      query.headers.set('x-omni-secret', a.pairs[b.pin]!['secret']);
      final details = jsonDecode(
        await utf8.decoder.bind(await query.close()).join(),
      );
      final previousGrant = details['shareRevision'];
      expect(previousGrant, isNotEmpty);
      // Withdrawing our own shares must not break our incoming connection.
      await a.setShareRoots([root.path]);
      await a.setSharePeer(b.pin, true);
      await a.setSharePeer(b.pin, false);
      await a.setShareRoots([]);
      expect(withdrawn, isEmpty);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=3-7');
      final response = await request.close();
      expect(response.statusCode, 206);
      expect(
        response.headers.value(HttpHeaders.contentRangeHeader),
        'bytes 3-7/32',
      );
      expect(await response.expand((v) => v).toList(), [3, 4, 5, 6, 7]);
      final invalid = await client.getUrl(Uri.parse(url));
      invalid.headers.set(HttpHeaders.rangeHeader, 'bytes=40-50');
      final invalidResponse = await invalid.close();
      expect(invalidResponse.statusCode, 416);
      await invalidResponse.drain<void>();
      final handle = await file.open(mode: FileMode.write);
      await handle.truncate(64 * 1024 * 1024);
      await handle.close();
      final active = await (await client.getUrl(Uri.parse(url))).close();
      final iterator = StreamIterator<List<int>>(active);
      expect(await iterator.moveNext(), isTrue);
      var received = iterator.current.length;
      await b.setSharePeer(a.pin, false);
      try {
        while (await iterator.moveNext().timeout(const Duration(seconds: 10))) {
          received += iterator.current.length;
        }
      } on TimeoutException {
        rethrow;
      } catch (_) {}
      await iterator.cancel();
      expect(received, lessThan(64 * 1024 * 1024));
      await expectLater(a.sharedSongs(peer), throwsA(isA<HttpException>()));
      final after = await (await client.getUrl(Uri.parse(url))).close();
      expect(after.statusCode, 403);
      await after.drain<void>();
      expect(withdrawn, [b.pin]);
      await expectLater(
        a.streamShared(tracks.single),
        throwsA(isA<LibraryAccessDenied>()),
      );

      // A delayed event for the previous grant must not stop a new one.
      await b.setSharePeer(a.pin, true);
      final renewed = await a.streamShared(tracks.single);
      final oldNotice = await peerClient.postUrl(
        Uri.https('127.0.0.1:${a.listeningPort}', '$syncApi/library/revoke'),
      );
      oldNotice.headers.set('x-omni-id', b.pin);
      oldNotice.headers.set('x-omni-secret', b.pairs[a.pin]!['secret']);
      oldNotice.write(jsonEncode({'revision': previousGrant}));
      final receipt = await oldNotice.close();
      expect(receipt.statusCode, 200);
      await receipt.drain<void>();
      expect(withdrawn, [b.pin]);
      final part = await client.getUrl(Uri.parse(renewed));
      part.headers.set(HttpHeaders.rangeHeader, 'bytes=0-3');
      final fresh = await part.close();
      expect(fresh.statusCode, 206);
      await fresh.drain<void>();

      // Simulate an unreachable receiver. The next successful, authenticated
      // sync must notice that the previously shared directory is no longer offered.
      b.peers.remove(a.pin);
      await b.setShareRoots([]);
      expect(withdrawn, [b.pin]);
      await a.sync(peer);
      expect(withdrawn, [b.pin, b.pin]);
      await a.sync(peer);
      expect(withdrawn, hasLength(2));
    },
  );

  test(
    'manual legacy discovery never sends credentials or allows transfer',
    () async {
      final legacy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => legacy.close(force: true));
      final requests = <HttpRequest>[];
      legacy.listen((request) {
        requests.add(request);
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'alias': 'Legacy'}));
        request.response.close();
      });
      final db = Store.memory();
      final lan = Lan(
        db,
        Journal(db, 'device'),
        {'alias': 'A'},
        () {},
        (_) {},
        (_, _, _) async => true,
        (_, _) async {},
        () async {},
      );
      addTearDown(() async {
        await lan.stop();
        await db.close();
      });
      await lan.start(loopback: true);
      await lan.probe('127.0.0.1', tcp: legacy.port);
      final peer = lan.peers.values.single;
      expect(peer.secure, isFalse);
      expect(requests.single.uri.path, '$localApi/register');
      expect(requests.single.headers.value('x-omni-secret'), isNull);
      await expectLater(lan.pair(peer, '123456'), throwsStateError);
      await expectLater(lan.send(peer, []), throwsStateError);
    },
  );

  test('handoff rejects unconfirmed and malformed queue', () async {
    Lan device(String name) {
      final db = Store.memory();
      final lan = Lan(
        db,
        Journal(db, name),
        {'alias': name},
        () {},
        (_) {},
        (_, _, _) async => true,
        (_, _) async {},
        () async {},
      );
      addTearDown(() async {
        await lan.stop();
        await db.close();
      });
      return lan;
    }

    final a = device('A'), b = device('B');
    await a.start(loopback: true);
    await b.start(loopback: true);
    await a.probe('127.0.0.1', tcp: b.listeningPort);
    final peer = a.peers[b.pin]!;
    b.newCode();
    await a.pair(peer, b.code);
    b.onHandoff = (_, _, _, _) async => false;
    await expectLater(
      a.handoff(peer, ['l:missing'], 0, 0),
      throwsA(isA<HttpException>()),
    );
    await expectLater(a.handoff(peer, [], 0, 0), throwsA(isA<HttpException>()));
    List<String>? received;
    b.onHandoff = (keys, index, position, valid) async {
      expect(valid(), isTrue);
      received = keys;
      return index == 0 && position == 1234;
    };
    await a.handoff(peer, ['l:available'], 0, 1234);
    expect(received, ['l:available']);
    await b.forget(a.pin);
    await expectLater(
      a.handoff(peer, ['l:available'], 0, 1234),
      throwsA(isA<HttpException>()),
    );
  });
  test(
    'handoff expires and becomes invalid after unpair during callback',
    () async {
      Lan device(String name) {
        final db = Store.memory();
        final lan = Lan(
          db,
          Journal(db, name),
          {'alias': name},
          () {},
          (_) {},
          (_, _, _) async => true,
          (_, _) async {},
          () async {},
        );
        addTearDown(() async {
          await lan.stop();
          await db.close();
        });
        return lan;
      }

      final a = device('A'), b = device('B');
      await a.start(loopback: true);
      await b.start(loopback: true);
      await a.probe('127.0.0.1', tcp: b.listeningPort);
      final peer = a.peers[b.pin]!;
      b.newCode();
      await a.pair(peer, b.code);
      final client = HttpClient()..badCertificateCallback = (_, _, _) => true;
      addTearDown(() => client.close(force: true));
      Future<int> send(String requestId) async {
        final request = await client.postUrl(
          Uri.parse('https://127.0.0.1:${b.listeningPort}$syncApi/handoff'),
        );
        request.headers.set('x-omni-id', a.pin);
        request.headers.set('x-omni-secret', a.pairs[b.pin]!['secret']);
        request.headers.contentType = ContentType.json;
        request.write(
          jsonEncode({
            'keys': ['l:track'],
            'index': 0,
            'position': 0,
            'requestId': requestId,
            'ttlMs': 1000,
          }),
        );
        final response = await request.close();
        await response.drain<void>();
        return response.statusCode;
      }

      b.onHandoff = (_, _, _, valid) async => valid();
      const replay = '00000000-0000-0000-0000-000000000003';
      expect(await send(replay), 200);
      expect(await send(replay), 409);
      bool? validAfterDelay;
      b.onHandoff = (_, _, _, valid) async {
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        validAfterDelay = valid();
        return true;
      };
      const first = '00000000-0000-0000-0000-000000000001';
      expect(await send(first), 409);
      expect(validAfterDelay, isFalse);
      final entered = Completer<void>(), release = Completer<void>();
      bool? validAfterUnpair;
      b.onHandoff = (_, _, _, valid) async {
        entered.complete();
        await release.future;
        validAfterUnpair = valid();
        return true;
      };
      final pending = send('00000000-0000-0000-0000-000000000002');
      await entered.future.timeout(const Duration(seconds: 5));
      await b.forget(a.pin);
      release.complete();
      expect(await pending, 409);
      expect(validAfterUnpair, isFalse);
    },
  );
}

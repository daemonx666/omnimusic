import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/player/deck.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/lan.dart';

void main() {
  const lib = String.fromEnvironment('MPV_LIBRARY');
  if (lib.isEmpty) return;
  TestWidgetsFlutterBinding.ensureInitialized();
  test('two native players exchange an authorized shared track and restore local playback', () async {
    final defaultOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() {
      HttpOverrides.global = defaultOverrides;
    });
    MediaKit.ensureInitialized(libmpv: lib);
    final root = await Directory.systemTemp.createTemp('omni-native-handoff-');
    final track = await File('assets/studio/dawn.mp3')
        .copy('${root.path}/dawn.mp3');
    final song = Song(
      'p:omni.studio:dawn',
      'Dawn',
      path: track.path,
      ms: 27000,
    );
    Future<({Deck deck, Lan lan})> device(
      String id, {
      bool owner = false,
    }) async {
      final db = Store.memory();
      final lan = Lan(
        db,
        Journal(db, id),
        {'alias': id, 'folder': root.path},
        () {},
        (_) {},
        (_, _, _) async => false,
        (_, _) async {},
        () async {},
      );
      final deck = Deck(
        db,
        (s) async => s.key.startsWith('lan:')
            ? Media(await lan.streamShared(s))
            : localFile(s),
        (_) {},
      );
      addTearDown(() async {
        await deck.close();
        await lan.stop();
        await db.close();
      });
      if (owner) {
        await db.saveTrack(song);
        await db.customStatement('INSERT INTO files VALUES(?,?,?,?,?,?)', [
          track.path,
          root.path,
          song.key,
          '1',
          null,
          null,
        ]);
      }
      await lan.start(loopback: true);
      await deck.init({});
      await (deck.player.platform as dynamic).setProperty('ao', 'null');
      lan.onHandoff = (keys, at, ms, stillValid) async {
        try {
          final tracks = await lan.resolveHandoff(keys, {
            for (final item in await db.library()) item.key: item,
          });
          return await deck.receive(tracks, at, ms, stillValid: stillValid);
        } catch (_) {
          return false;
        }
      };
      return (deck: deck, lan: lan);
    }

    final a = await device('owner', owner: true), b = await device('listener');
    await a.lan.probe('127.0.0.1', tcp: b.lan.listeningPort);
    final peer = a.lan.peers[b.lan.pin]!;
    b.lan.newCode();
    await a.lan.pair(peer, b.lan.code);
    await a.deck.replace([song]);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await expectLater(
      a.lan.handoff(peer, [song.key], 0, 500),
      throwsA(isA<HttpException>()),
    );
    expect(a.deck.playing, true);
    await a.lan.setShareRoots([root.path]);
    await a.lan.setSharePeer(b.lan.pin, true);
    await a.lan.handoff(peer, [song.key], 0, 1100);
    expect(b.deck.playing, isTrue);
    expect(b.deck.position.value.inMilliseconds, greaterThan(1100));
    expect(b.deck.current!.path, isNull);
    await a.deck.pause();
    final incoming = b.deck.current!.key;
    expect(incoming, startsWith('lan:'));
    expect(await b.deck.revokeShared('unrelated-peer'), isFalse);
    expect(b.deck.playing, isTrue);
    final ended = Completer<bool>();
    b.lan.onShareRevoked = (id) async {
      final stopped = await b.deck.revokeShared(id);
      if (!ended.isCompleted) ended.complete(stopped);
    };
    await a.lan.setSharePeer(b.lan.pin, false);
    expect(await ended.future.timeout(const Duration(seconds: 5)), isTrue);
    expect(b.deck.loaded, isFalse);
    expect(b.deck.playing, isFalse);
    expect(b.deck.current?.key, incoming);
    await b.deck.play();
    expect(b.deck.playing, isFalse);
    expect(b.deck.loaded, isFalse);
    await a.lan.setSharePeer(b.lan.pin, true);
    await b.deck.play();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(b.deck.playing, isTrue);
    expect(await a.deck.revokeShared(b.lan.pin), isFalse);
    await b.lan.handoff(b.lan.peers[a.lan.pin]!, [incoming], 0, 1800);
    await b.deck.pause();
    expect(a.deck.current!.path, track.path);
    expect(a.deck.playing, isTrue);
    expect(a.deck.position.value.inMilliseconds, greaterThan(1800));
  }, timeout: const Timeout(Duration(seconds: 80)));
}

// Optional, interactive acceptance against a *dedicated* Android emulator.
// See docs/lan.md. The host binds only loopback. The device under test must
// already contain the three Studio Sessions files and show its own code.
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/library/scanner.dart';
import 'package:omnimusic/core/player/deck.dart';
import 'package:omnimusic/core/sync/journal.dart';
import 'package:omnimusic/core/transfer/lan.dart';

import 'emulator_support.dart';

void main() {
  const lib = String.fromEnvironment('MPV_LIBRARY');
  final serial = Platform.environment['OMNI_TEST_SERIAL'];
  final avd = Platform.environment['OMNI_TEST_AVD'];
  final code = Platform.environment['OMNI_TEST_CODE'];
  if (serial == null || avd == null || code == null || lib.isEmpty) return;
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Android app pairs, syncs, streams and hands off in both directions', () async {
    if (!RegExp(r'^\d{6}$').hasMatch(code)) {
      throw StateError('A fresh six-digit code is required');
    }
    final guest = AndroidPeer(serial, avd);
    await guest.verify();
    MediaKit.ensureInitialized(libmpv: lib);
    final home = await Directory.systemTemp.createTemp('omni-peer-');
    final media = await Directory('${home.path}/music').create();
    for (final name in ['dawn', 'tram', 'tide']) {
      await File('assets/studio/$name.mp3').copy('${media.path}/$name.mp3');
    }
    final db = Store.memory();
    final journal = Journal(db, uid());
    final errors = <String>[];
    final lan = Lan(
      db,
      journal,
      {'alias': 'OmniMusic test host', 'folder': home.path},
      () {},
      errors.add,
      (_, _, _) async => false,
      (_, _) async {},
      () async {},
    );
    final deck = Deck(db, localFile, errors.add);
    Timer? keepAlive;
    addTearDown(() async {
      keepAlive?.cancel();
      await lan.stop();
      await deck.close();
      await db.close();
    });
    final scanner = Scanner(db, '${home.path}/covers');
    expect((await scanner.scan(media.path)).failed, 0);
    final local = {for (final s in await db.library()) s.key: s};
    expect(local.length, 3);
    await deck.init(local);
    await (deck.player.platform as dynamic).setProperty('ao', 'null');
    final dst = await guest.connect(lan);
    Future<void> register() => lan.probe('127.0.0.1', tcp: dst);
    await register();
    final peer = lan.peers.values.single;
    expect(peer.omni, isTrue);
    expect(peer.secure, isTrue);
    final key = uid();
    await journal.edit(
      'create',
      list: key,
      name: 'Studio · ${key.substring(0, 6)}',
    );
    for (final song in local.values) {
      await journal.edit('add', list: key, song: song);
    }
    await lan.pair(peer, code);
    expect(lan.pairs[peer.pin]?['push'], greaterThanOrEqualTo(4));
    keepAlive = Timer.periodic(const Duration(seconds: 10), (_) {
      unawaited(
        register().catchError(
          (Object e) => errors.add(e.runtimeType.toString()),
        ),
      );
    });
    stdout.writeln('PAIRED and pushed a three-track playlist');
    Future<void> state(String expected, {int? count, String? title}) async {
      final timer = Stopwatch()..start();
      while (timer.elapsed < const Duration(seconds: 15)) {
        final result = await guest.adb(['shell', 'dumpsys', 'media_session']);
        final part = result.split('package=io.github.daemonx666.omnimusic');
        if (part.length == 2) {
          final section = part.last.split('package=').first;
          if (section.contains('state=PlaybackState {state=$expected(') &&
              (count == null || section.contains('size=$count')) &&
              (title == null || section.contains('description=$title,'))) {
            return;
          }
        }
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      throw StateError('Missing Android playback state: $expected');
    }

    // A uniquely tagged copy is not present in the Android MediaStore.
    final sharedName = 'Omni test ${key.substring(0, 6)}';
    final sample = await File('assets/studio/tide.mp3')
        .copy('${media.path}/peer-${key.substring(0, 6)}.mp3');
    await writeTags(sample.path, {'title': sharedName}, null, null);
    expect((await scanner.scan(media.path)).failed, 0);
    final shared = (await db.library()).singleWhere(
      (s) => s.title == sharedName,
    );
    await lan.setShareRoots([media.path]);
    await lan.setSharePeer(peer.pin, true);
    await lan.handoff(peer, [shared.key], 0, 1200);
    await state('PLAYING', count: 1, title: sharedName);
    stdout.writeln('SHARED guest decoded a host-only track');
    await lan.setSharePeer(peer.pin, false);
    await expectLater(
      lan.handoff(peer, [shared.key], 0, 1200),
      throwsA(isA<HttpException>()),
    );
    final received = Completer<void>();
    lan.onHandoff = (keys, index, position, stillValid) async {
      if (!stillValid() || position <= 0 || keys.length != 3) return false;
      final selection = await lan.resolveHandoff(keys, local);
      final started = await deck.receive(
        selection,
        index,
        position,
        stillValid: stillValid,
      );
      if (started && !received.isCompleted) received.complete();
      return started;
    };
    await deck.replace(local.values.toList());
    await deck.seek(const Duration(milliseconds: 8500));
    stdout.writeln('LOCAL starting a three-track queue at 8.5 seconds');
    await lan.handoff(peer, local.keys.toList(), 0, 8500);
    await state('PLAYING', count: 3);
    await deck.pause();
    stdout.writeln(
      'ACTION Android Devices → OmniMusic test host → Continue on this device',
    );
    await received.future.timeout(const Duration(minutes: 3));
    await state('PAUSED');
    expect(deck.playing, isTrue);
    expect(deck.tracks, hasLength(3));
    await deck.pause();
    stdout.writeln('RECEIVED Android paused after host playback advanced');
    stdout.writeln('ACTION accept the generated file in the test app');
    await lan.send(peer, [sample]);
    stdout.writeln('TRANSFER complete for ${await sample.length()} bytes');
    if (Platform.environment['OMNI_TEST_ALBUM'] == '1') {
      final label = key.substring(0, 6);
      final cover = await File(
        'macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_256.png',
      ).readAsBytes();
      final batch = <File>[];
      for (final id in ['dawn', 'tide', 'tram']) {
        final item = await File('assets/studio/$id.mp3')
            .copy('${media.path}/album-$label-$id.mp3');
        await writeTags(
          item.path,
          {
            'title': 'Fixture $id $label',
            'artist': 'OmniMusic Studio',
            'album': 'OmniAlbum $label',
          },
          cover,
          '[00:00.50]Studio $id $label',
        );
        batch.add(item);
        final digest = await sha256.bind(item.openRead()).first;
        stdout.writeln('ALBUM $label $id $digest');
      }
      expect((await scanner.scan(media.path)).failed, 0);
      final tracks = (await db.library()).where(
        (s) => s.album == 'OmniAlbum $label',
      );
      expect(tracks, hasLength(3));
      expect(tracks.every((s) => s.cover != null), isTrue);
      stdout.writeln('ACTION accept three files for OmniAlbum $label');
      await lan.send(peer, batch);
      stdout.writeln('ALBUM delivered three tracks');
    }
    await lan.sync(peer);
    await lan.forget(peer.pin);
    expect(lan.pairs, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 7)));
}

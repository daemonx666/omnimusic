import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/player/deck.dart';

void main() {
  const lib = String.fromEnvironment('MPV_LIBRARY');
  const folder = String.fromEnvironment('AUDIO_FIXTURES');
  if (lib.isEmpty || folder.isEmpty) return;
  TestWidgetsFlutterBinding.ensureInitialized();
  test('a local queue is bounded by the first unreadable track', () async {
    MediaKit.ensureInitialized(libmpv: lib);
    final db = Store.memory();
    final errors = <String>[], denied = <String>[];
    final deck = Deck(db, localFile, errors.add)
      ..onLocalUnavailable = (s) => denied.add(s.key);
    addTearDown(() async {
      await deck.close();
      await db.close();
    });
    final first = Song('l:playable', 'Before', path: '$folder/first.flac');
    final gone = Song('l:missing', 'Missing', path: '$folder/not-present.mp3');
    final last = Song('l:still-here', 'After', path: '$folder/second.mp3');
    for (final item in [first, gone, last]) {
      await db.saveTrack(item);
    }
    await deck.init({});
    await (deck.player.platform as dynamic).setProperty('ao', 'null');
    await deck.setMode(Mode.repeat);
    await deck.replace([last]);
    await deck.player.stream.position
        .firstWhere((v) => v > Duration.zero)
        .timeout(const Duration(seconds: 4));
    await deck.replace([gone, first]);
    expect(deck.current?.key, last.key);
    expect(deck.playing, isTrue);
    expect(deck.tracks, [last]);
    expect(denied, [gone.key]);
    await deck.replace([gone, last], 1);
    expect(deck.player.state.playlist.medias, hasLength(1));
    expect(deck.player.state.playlistMode, PlaylistMode.none);
    expect(denied, [gone.key]);
    await deck.replace([first, gone, last]);
    expect(deck.player.state.playlist.medias, hasLength(1));
    expect(deck.player.state.playlistMode, PlaylistMode.none);
    await deck.playbackState
        .firstWhere((s) => s.queueIndex == 1 && !s.playing && !deck.opening)
        .timeout(const Duration(seconds: 8));
    expect(deck.current?.key, gone.key);
    expect(deck.loaded, isFalse);
    expect(deck.playing, isFalse);
    expect(denied, [gone.key, gone.key]);
    expect(deck.counts[gone.key], isNull);
    expect(deck.recent, isNot(contains(gone.key)));
    expect(errors.where((e) => e.contains(folder)), isEmpty);
    await deck.skipToNext();
    expect(deck.current?.key, last.key);
    expect(deck.playing, isTrue);
  });

  test('empty and damaged audio cannot start a phantom play', () async {
    MediaKit.ensureInitialized(libmpv: lib);
    final db = Store.memory();
    final errors = <String>[], failed = <String>[];
    final deck = Deck(db, localFile, errors.add)
      ..onLocalUnavailable = (s) => failed.add(s.key);
    addTearDown(() async {
      await deck.close();
      await db.close();
    });
    final dir = await Directory.systemTemp.createTemp('omni-audio-check-');
    final empty = await File('${dir.path}/empty.mp3').create();
    final corrupt = await File('${dir.path}/bad.flac')
        .writeAsBytes(List<int>.filled(8192, 0));
    final a = Song('l:zero', 'Empty', path: empty.path);
    final b = Song('l:bad', 'Damaged', path: corrupt.path);
    await db.saveTrack(a);
    await db.saveTrack(b);
    await deck.init({});
    await (deck.player.platform as dynamic).setProperty('ao', 'null');
    await expectLater(localFile(a), throwsA(isA<FileSystemException>()));
    await deck.replace([a]);
    expect(failed, [a.key]);
    expect(deck.tracks, isEmpty);
    await deck.replace([b]);
    final deadline = Stopwatch()..start();
    while (failed.length == 1 &&
        deadline.elapsed < const Duration(seconds: 9)) {
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }
    expect(failed, [a.key, b.key]);
    expect(deck.playing, isFalse);
    expect(deck.playbackState.value.playing, isFalse);
    expect(deck.counts, isEmpty);
    expect(deck.recent, isEmpty);
    expect(await db.rows('SELECT * FROM history'), isEmpty);
    expect(errors.where((e) => e.contains(dir.path)), isEmpty);
  });

  test('native decode, automatic track change, seek and saved queue', () async {
    MediaKit.ensureInitialized(libmpv: lib);
    final db = Store.memory();
    final errors = <String>[];
    final deck = Deck(db, localFile, errors.add);
    addTearDown(() async {
      await deck.close();
      await db.close();
    });
    final songs = [
      for (final name in ['first.flac', 'second.mp3'])
        Song('l:$name', name, path: '$folder/$name'),
    ];
    for (final s in songs) {
      expect(File(s.path!).existsSync(), isTrue);
      await db.saveTrack(s);
    }
    await deck.init({});
    await (deck.player.platform as dynamic).setProperty('ao', 'null');
    final switched = Completer<void>();
    deck.events.addListener(() {
      if (deck.index == 1 && !switched.isCompleted) switched.complete();
    });
    await deck.replace(songs);
    final version = deck.actionVersion;
    await switched.future.timeout(const Duration(seconds: 10));
    expect(deck.current?.title, 'second.mp3');
    expect(deck.actionVersion, version);
    expect(await deck.pauseForHandoff(version), isTrue);
    expect(deck.actionVersion, greaterThan(version));
    final manualVersion = deck.actionVersion;
    await deck.pause();
    expect(await deck.pauseForHandoff(manualVersion), isFalse);
    await deck.seek(const Duration(milliseconds: 500));
    final snapshot = await db.read('app', 'playback');
    expect(snapshot['index'], 1);
    expect(snapshot['queue'], songs.map((e) => e.key).toList());
    expect(snapshot['position'], closeTo(500, 140));
    expect(errors, isEmpty);
    expect(deck.playing, false);
    final restored = Deck(db, localFile, errors.add);
    addTearDown(restored.close);
    await restored.init({for (final song in songs) song.key: song});
    expect(restored.current?.title, 'second.mp3');
    expect(restored.position.value.inMilliseconds, closeTo(500, 140));
    expect(restored.playing, false);
    await restored.enqueueAll(songs, next: true);
    expect(restored.tracks, hasLength(4));
    expect(restored.queue.value, hasLength(4));
  });
  test(
    'local repeat wraps inside the decoder and still reaches appended tracks',
    () async {
      MediaKit.ensureInitialized(libmpv: lib);
      final db = Store.memory(), errors = <String>[];
      final deck = Deck(db, localFile, errors.add);
      addTearDown(() async {
        await deck.close();
        await db.close();
      });
      final songs = [
        for (final name in ['first.flac', 'second.mp3'])
          Song('l:$name', name, path: '$folder/$name'),
      ];
      for (final song in songs) {
        await db.saveTrack(song);
      }
      await deck.init({});
      await (deck.player.platform as dynamic).setProperty('ao', 'null');
      await deck.setMode(Mode.repeat);
      await deck.replace(songs, 1);
      expect(deck.player.state.playlistMode, PlaylistMode.loop);
      expect(deck.index, 1);
      final states = <bool>[];
      final listener = deck.playbackState.listen((s) => states.add(s.playing));
      addTearDown(listener.cancel);
      Future<void> reached(int index) async {
        await deck.playbackState
            .firstWhere((s) => s.playing && s.queueIndex == index)
            .timeout(const Duration(seconds: 12));
      }

      await reached(0);
      await reached(1);
      // The native playlist index may change before the first decoded frame.
      if (deck.counts[songs.last.key] != 2) {
        await deck.player.stream.position
            .firstWhere(
              (p) => p > Duration.zero && deck.counts[songs.last.key] == 2,
            )
            .timeout(const Duration(seconds: 3));
      }
      expect(states, isNotEmpty);
      expect(states, everyElement(isTrue));
      expect(deck.counts[songs.last.key], 2);
      await deck.enqueueAll([songs.first]);
      expect(deck.player.state.playlistMode, PlaylistMode.none);
      await reached(2);
      expect(deck.current?.key, songs.first.key);
      await deck.scheduleSleep(endOfTrack: true, fade: 0);
      expect(deck.player.state.playlistMode, PlaylistMode.none);
      await deck.playbackState
          .firstWhere((s) => !s.playing)
          .timeout(const Duration(seconds: 7));
      expect(deck.index, 2);
      await deck.select(0, at: const Duration(milliseconds: 500));
      expect(deck.player.state.playlistMode, PlaylistMode.none);
      await reached(1);
      // The old native position can remain cached until the next timestamp.
      expect(deck.position.value.inMilliseconds, lessThan(500));
      final nextPosition = await deck.player.stream.position
          .firstWhere((d) => d > Duration.zero)
          .timeout(const Duration(seconds: 4));
      expect(nextPosition.inMilliseconds, lessThan(500));
      final handoffVersion = deck.actionVersion;
      await deck.skipToNext();
      expect(await deck.pauseForHandoff(handoffVersion), isFalse);
      expect(errors, isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 50)),
  );

  test('sleep fade, gain, no duplicate resumes and timer boundary', () async {
    MediaKit.ensureInitialized(libmpv: lib);
    final db = Store.memory(), errors = <String>[];
    final deck = Deck(db, localFile, errors.add);
    addTearDown(() async {
      await deck.close();
      await db.close();
    });
    final songs = [
      for (final name in ['first.flac', 'second.mp3'])
        Song('l:$name', name, path: '$folder/$name'),
    ];
    for (final song in songs) {
      await db.saveTrack(song);
    }
    await deck.init({});
    await (deck.player.platform as dynamic).setProperty('ao', 'null');
    await deck.replace(songs, 1);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await deck.setTrackGain(-6);
    await deck.setNormalization(true);
    // mpv cubes its volume, so half the amplitude is 79% of the number.
    expect(deck.effectiveVolume, closeTo(67.5, 0.4));
    await deck.pause();
    await deck.play();
    await Future<void>.delayed(const Duration(milliseconds: 180));
    expect(deck.counts[songs[1].key], 1);
    await deck.scheduleSleep(after: const Duration(milliseconds: 750), fade: 1);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(deck.effectiveVolume, lessThan(60));
    await Future<void>.delayed(const Duration(milliseconds: 650));
    expect(deck.playing, isFalse);
    expect(deck.sleepUntil, isNull);
    await deck.scheduleSleep(endOfTrack: true, fade: 0);
    await deck.select(0);
    await Future<void>.delayed(const Duration(milliseconds: 2200));
    expect(deck.index, 0);
    expect(deck.playing, isFalse);
    expect(deck.stopAfterTrack, isFalse);
    expect(errors, isEmpty);
  });

  test(
    'acknowledge decoded handoff, fail closed, abort in-flight open',
    () async {
      MediaKit.ensureInitialized(libmpv: lib);
      final db = Store.memory(), errors = <String>[];
      var gate = Completer<void>(), entered = Completer<void>();
      final deck = Deck(db, (song) async {
        if (song.key == 'l:slow') {
          entered.complete();
          await gate.future;
        }
        return localFile(song);
      }, errors.add);
      addTearDown(() async {
        await deck.close();
        await db.close();
      });
      final valid = Song('l:ok', 'OK', path: '$folder/second.mp3');
      final missing = Song(
        'l:missing',
        'Missing',
        path: '$folder/not-present.mp3',
      );
      final slow = Song('l:slow', 'Slow', path: '$folder/second.mp3');
      for (final song in [valid, missing, slow]) {
        await db.saveTrack(song);
      }
      await deck.init({});
      await (deck.player.platform as dynamic).setProperty('ao', 'null');
      expect(await deck.receive([valid], 0, 300), isTrue);
      expect(deck.playing, isTrue);
      await deck.pause();
      expect(await deck.receive([missing], 0, 200), isFalse);
      expect(deck.counts[missing.key] ?? 0, 0);
      expect(deck.counts[valid.key], 1);
      expect(deck.current?.key, valid.key);
      expect(deck.playing, isFalse);
      var permitted = true;
      final expired = deck.receive([slow], 0, 500, stillValid: () => permitted);
      await entered.future.timeout(const Duration(seconds: 5));
      permitted = false;
      gate.complete();
      expect(await expired, isFalse);
      expect(deck.current?.key, valid.key);
      expect(deck.playing, isFalse);
      expect(deck.counts[slow.key] ?? 0, 0);
      entered = Completer<void>();
      gate = Completer<void>();
      final pending = deck.replace([slow]);
      await entered.future.timeout(const Duration(seconds: 5));
      await deck.pause();
      gate.complete();
      await pending;
      expect(deck.playing, isFalse);
      expect(deck.opening, isFalse);
    },
  );

  test(
    'handoff at EOF restores the old queue without counting trial tracks',
    () async {
      MediaKit.ensureInitialized(libmpv: lib);
      final db = Store.memory(), errors = <String>[];
      final deck = Deck(db, localFile, errors.add);
      addTearDown(() async {
        await deck.close();
        await db.close();
      });
      final path = '$folder/second.mp3';
      final old = Song('l:before', 'Before', path: path);
      final trial = Song('p:trial:one', 'Trial', path: path);
      final next = Song('p:trial:two', 'Trial next', path: path);
      await db.saveTrack(old);
      await deck.init({});
      await (deck.player.platform as dynamic).setProperty('ao', 'null');
      await deck.replace([old]);
      final duration = deck.length.value > Duration.zero
          ? deck.length.value
          : await deck.player.stream.duration
                .firstWhere((d) => d > Duration.zero)
                .timeout(const Duration(seconds: 8));
      await deck.pause();
      final oldCount = deck.counts[old.key] ?? 0;
      expect(
        await deck.receive([trial, next], 0, duration.inMilliseconds),
        isFalse,
      );
      expect(deck.current?.key, old.key);
      expect(deck.tracks.map((s) => s.key), [old.key]);
      expect(deck.playing, isFalse);
      expect(deck.counts[old.key] ?? 0, oldCount);
      expect(deck.counts[trial.key] ?? 0, 0);
      expect(deck.counts[next.key] ?? 0, 0);
      final history = await db.rows(
        'SELECT track FROM history WHERE track IN (?,?)',
        [trial.key, next.key],
      );
      expect(history, isEmpty);
      expect(
        await db.rows('SELECT key FROM tracks WHERE key IN (?,?)', [
          trial.key,
          next.key,
        ]),
        isEmpty,
      );
      final saved = await db.read('app', 'playback');
      expect(saved['queue'], [old.key]);
      expect(saved['index'], 0);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    '5000 queue entries persist once and system commands use relative offsets',
    () async {
      MediaKit.ensureInitialized(libmpv: lib);
      final db = Store.memory();
      addTearDown(db.close);
      final songs = [
        Song('l:even', 'Even', path: '$folder/second.mp3'),
        Song('l:odd', 'Odd', path: '$folder/first.flac'),
      ];
      for (final song in songs) {
        await db.saveTrack(song);
      }
      final lookup = {for (final song in songs) song.key: song};
      final list = List<String>.generate(5000, (index) => songs[index % 2].key);
      await db.put('app', 'playback', {
        'queue': list,
        'index': 2500,
        'position': 300,
      });
      final errors = <String>[];
      final deck = Deck(db, localFile, errors.add);
      addTearDown(deck.close);
      await deck.init(lookup);
      await (deck.player.platform as dynamic).setProperty('ao', 'null');
      expect(deck.index, 2500);
      expect(deck.queue.value.length, Deck.systemQueueLimit);
      expect(deck.playbackState.value.queueIndex, 50);
      expect(deck.tracks.length, 5000);
      await deck.skipToQueueItem(52);
      await deck.pause();
      expect(deck.index, 2502);
      final record = await db.read('app', 'playbackQueue');
      expect(record['queue'], list);
      Future<int> rowId() async => (await db.rows(
        "SELECT rowid FROM records WHERE bucket='app' AND id='playbackQueue'",
      )).single['rowid'];
      final original = await rowId();
      await deck.persist();
      expect(await rowId(), original);
      final restored = Deck(db, localFile, errors.add);
      addTearDown(restored.close);
      await restored.init(lookup);
      expect(restored.index, 2502);
      expect(restored.tracks.length, 5000);
      expect(restored.playing, isFalse);
      expect(
        restored.queue.value[restored.playbackState.value.queueIndex!].id,
        songs.first.key,
      );
      expect(errors, isEmpty);
    },
  );
  test(
    'native decoder opens at a late offset and confirms a replacement queue',
    () async {
      MediaKit.ensureInitialized(libmpv: lib);
      final db = Store.memory();
      final errors = <String>[];
      final deck = Deck(db, localFile, errors.add);
      addTearDown(() async {
        await deck.close();
        await db.close();
      });
      final files = ['dawn', 'tide', 'tram'];
      final tracks = [
        for (final f in files)
          Song(
            'l:$f',
            f,
            // A device has no project folder. Copy the files next to the
            // other samples there.
            path: File('assets/studio/$f.mp3').existsSync()
                ? File('assets/studio/$f.mp3').absolute.path
                : '$folder/$f.mp3',
          ),
      ];
      for (final track in tracks) {
        await db.saveTrack(track);
      }
      await deck.init({});
      await (deck.player.platform as dynamic).setProperty('ao', 'null');
      expect(
        await deck.receive(tracks, 0, 13400),
        isTrue,
        reason: errors.join(),
      );
      expect(
        deck.position.value.inMilliseconds,
        inInclusiveRange(13401, 17500),
      );
      expect(
        await deck.receive(tracks.reversed.toList(), 1, 8500),
        isTrue,
        reason: errors.join(),
      );
      expect(deck.current?.key, tracks[1].key);
      expect(deck.counts[tracks[1].key], 1);
      expect(deck.position.value.inMilliseconds, inInclusiveRange(8501, 12600));
      expect(errors, isEmpty);
    },
  );

  test('restore position belongs only to the original queue entry', () async {
    MediaKit.ensureInitialized(libmpv: lib);
    final db = Store.memory();
    final song = Song('l:kept', 'Kept', path: '$folder/second.mp3');
    final next = Song('l:next', 'Next', path: '$folder/first.flac');
    addTearDown(db.close);
    for (final selected in [1, 0]) {
      await db.put('app', 'playback', {
        'queue': ['l:gone', song.key, next.key],
        'index': selected,
        'position': 1700,
      });
      final deck = Deck(db, localFile, (_) {});
      await deck.init({song.key: song, next.key: next});
      expect(deck.index, 0);
      expect(deck.position.value.inMilliseconds, selected == 1 ? 1700 : 0);
      expect(deck.playing, isFalse);
      await deck.close();
    }
  });
}

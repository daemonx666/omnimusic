import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/player/deck.dart';

const _sampleRate = 48000;

Future<void> _until(bool Function() condition) async {
  final deadline = Stopwatch()..start();
  while (!condition()) {
    if (deadline.elapsed > const Duration(seconds: 10)) {
      fail('CUE playback did not reach the expected state');
    }
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

Future<void> _property(Player player, String key, String value) async {
  await (player.platform as dynamic).setProperty(key, value);
}

/// Each fixture owns a unique directory underneath the verification workspace.
/// The generated waveform is continuous across the logical CUE boundaries.
class _Fixture {
  final Directory directory;
  final Store db;
  final List<int> pcm;
  final List<Song> songs;
  final errors = <String>[], resolved = <String>[], completed = <String>[];
  final decoders = <Player>[];
  late final Deck deck;
  bool closed = false;
  Future<void> Function(Song)? beforeResolve;

  _Fixture(this.directory, this.db, this.pcm, this.songs) {
    deck =
        Deck(db, (song) async {
            resolved.add(song.key);
            await beforeResolve?.call(song);
            return localFile(song);
          }, errors.add)
          ..onCreate = (player) async {
            decoders.add(player);
            await _property(player, 'ao', 'null');
          }
          ..onTrackCompleted = (song) => completed.add(song.key);
  }

  static Future<_Fixture> create({int partMs = 1200}) async {
    final root = await Directory('build/verify/cue-playback')
        .create(recursive: true);
    final directory = await root.createTemp('run-');
    final frames = partMs * 3 * _sampleRate ~/ 1000;
    final wave = ByteData(44 + frames * 2);
    for (final (offset, word) in [
      (0, 0x46464952),
      (4, wave.lengthInBytes - 8),
      (8, 0x45564157),
      (12, 0x20746d66),
      (16, 16),
      (20, 0x10001),
      (24, _sampleRate),
      (28, _sampleRate * 2),
      (32, 0x100002),
      (36, 0x61746164),
      (40, frames * 2),
    ]) {
      wave.setUint32(offset, word, Endian.little);
    }
    for (var n = 0; n < frames; n++) {
      wave.setInt16(
        44 + n * 2,
        (13000 * sin(n * 2 * pi * 431 / _sampleRate)).round(),
        Endian.little,
      );
    }
    final file = await File('${directory.path}/album.wav')
        .writeAsBytes(wave.buffer.asUint8List());
    final songs = [
      for (var i = 0; i < 3; i++)
        Song(
          'l:cue-$i',
          'Part $i',
          path: file.absolute.path,
          ms: partMs,
          album: 'CUE album',
          meta: {
            'cue': '${directory.path}/album.cue',
            'cueStart': i * partMs,
            if (i < 2) 'cueEnd': (i + 1) * partMs,
            'track': i + 1,
          },
        ),
    ];
    final fixture = _Fixture(
      directory,
      Store.memory(),
      wave.buffer.asUint8List(44),
      songs,
    );
    for (final song in songs) {
      await fixture.db.saveTrack(song);
    }
    addTearDown(() async {
      await fixture.close();
      await fixture.db.close();
      await directory.delete(recursive: true);
    });
    return fixture;
  }

  Future<void> close() async {
    if (closed) return;
    closed = true;
    await deck.close();
  }
}

void main() {
  const lib = String.fromEnvironment('MPV_LIBRARY');
  if (lib.isEmpty) return;
  TestWidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized(libmpv: lib);

  test('one CUE decoder preserves PCM, notifications and history with crossfade enabled', () async {
    final f = await _Fixture.create();
    final output = File('${f.directory.path}/output.pcm');
    f.deck.onCreate = (player) async {
      f.decoders.add(player);
      await _property(player, 'ao', 'pcm');
      await _property(player, 'ao-pcm-file', output.absolute.path);
      await _property(player, 'ao-pcm-waveheader', 'no');
      await _property(player, 'audio-format', 's16');
      await _property(player, 'audio-samplerate', '$_sampleRate');
      await _property(player, 'audio-channels', 'mono');
    };
    await f.deck.init({});
    await f.deck.setVolume(100);
    await f.deck.setCrossfade(2);
    final seen = <String>{};
    final subscription = f.deck.mediaItem.listen((item) {
      if (item != null) seen.add(item.id);
    });
    addTearDown(subscription.cancel);
    await f.deck.replace(f.songs);
    final version = f.deck.actionVersion;
    expect(f.deck.player.state.playlist.medias, hasLength(1));
    expect(f.deck.player.state.playlist.medias.single.end, isNull);
    await _until(
      () =>
          f.deck.index == 2 && f.deck.player.state.completed && !f.deck.playing,
    );
    await f.close(); // Flush the PCM output before reading it.
    expect(f.resolved, [f.songs.first.key]);
    expect(f.decoders, hasLength(1));
    expect(f.deck.actionVersion, version);
    expect(seen, containsAll(f.songs.map((song) => song.key)));
    expect(f.completed, f.songs.map((song) => song.key).toList());
    expect(f.deck.counts, {for (final song in f.songs) song.key: 1});
    expect(f.deck.recent, f.songs.reversed.map((song) => song.key).toList());
    final history = await f.db.rows('SELECT track,plays FROM history');
    expect({
      for (final row in history) row['track']: row['plays'],
    }, f.deck.counts);
    expect(f.errors, isEmpty);
    final actual = await output.readAsBytes();
    expect(
      actual.length,
      f.pcm.length,
      reason: 'No frames may be dropped or repeated at CUE boundaries',
    );
    final expectedSamples = ByteData.sublistView(Uint8List.fromList(f.pcm));
    final actualSamples = ByteData.sublistView(actual);
    var delta = 0;
    for (var i = 0; i < actual.length; i += 2) {
      delta = max(
        delta,
        (actualSamples.getInt16(i, Endian.little) -
                expectedSamples.getInt16(i, Endian.little))
            .abs(),
      );
    }
    expect(delta, lessThanOrEqualTo(1));
  });

  test('queue selection and seeking use the selected CUE offset; A/B loops stay in that part', () async {
    final f = await _Fixture.create(partMs: 2400);
    await f.deck.init({});
    await f.deck.replace(f.songs);
    await _until(
      () => f.deck.position.value > const Duration(milliseconds: 150),
    );
    await f.deck.skipToQueueItem(1);
    await _until(
      () => f.deck.position.value > const Duration(milliseconds: 150),
    );
    await f.deck.pause();
    expect(f.deck.index, 1);
    expect(f.deck.length.value, const Duration(milliseconds: 2400));
    expect(
      f.deck.player.state.playlist.medias.single.start,
      const Duration(milliseconds: 2400),
    );
    await f.deck.seek(const Duration(milliseconds: 500));
    expect(f.deck.position.value, const Duration(milliseconds: 500));
    final snapshot = await f.db.read('app', 'playback');
    expect(snapshot['index'], 1);
    expect(snapshot['position'], 500);
    await _until(
      () => (f.deck.player.state.position.inMilliseconds - 2900).abs() < 150,
    );
    await f.deck.setLoop(
      const Duration(milliseconds: 200),
      const Duration(milliseconds: 900),
    );
    await f.deck.play();
    await _until(
      () => f.deck.position.value > const Duration(milliseconds: 600),
    );
    await _until(
      () => f.deck.position.value < const Duration(milliseconds: 550),
    );
    expect(f.deck.index, 1);
    expect(f.completed, isEmpty);
    expect(f.deck.counts[f.songs[1].key], 1);
    f.deck.clearLoop();
    await f.deck.skipToPrevious();
    expect(f.deck.index, 0);
    await f.deck.skipToNext();
    expect(f.deck.index, 1);
    expect(f.completed, isEmpty);
    expect(f.errors, isEmpty);
    expect(f.decoders, hasLength(1));
  });

  test('stop after track and repeat-one keep the CUE end boundary', () async {
    final f = await _Fixture.create();
    await f.deck.init({});
    await f.deck.scheduleSleep(endOfTrack: true, fade: 0);
    await f.deck.replace(f.songs);
    expect(
      f.deck.player.state.playlist.medias.single.end,
      const Duration(milliseconds: 1200),
    );
    await _until(() => f.deck.player.state.completed && !f.deck.playing);
    expect(f.deck.index, 0);
    expect(f.completed, [f.songs[0].key]);
    expect(f.deck.counts[f.songs[1].key], isNull);
    await _until(() => !f.deck.stopAfterTrack);
    await f.deck.setMode(Mode.one);
    await f.deck.select(1);
    expect(
      f.deck.player.state.playlist.medias.single.start,
      const Duration(milliseconds: 1200),
    );
    expect(
      f.deck.player.state.playlist.medias.single.end,
      const Duration(milliseconds: 2400),
    );
    await _until(
      () => f.completed.where((key) => key == f.songs[1].key).length >= 2,
    );
    await f.deck.pause();
    expect(f.deck.index, 1);
    expect(f.deck.counts[f.songs[2].key], isNull);
    expect(f.errors, isEmpty);
  });

  test('nonadjacent CUE selections stop before the omitted part', () async {
    final f = await _Fixture.create();
    await f.deck.init({});
    await f.deck.replace([f.songs[0], f.songs[2]]);
    expect(
      f.deck.player.state.playlist.medias.single.end,
      const Duration(milliseconds: 1200),
    );
    await _until(
      () =>
          f.deck.index == 1 &&
          f.deck.position.value > const Duration(milliseconds: 100),
    );
    expect(f.resolved, [f.songs[0].key, f.songs[2].key]);
    expect(f.deck.counts[f.songs[1].key], isNull);
    expect(f.completed, [f.songs[0].key]);
    expect(
      f.deck.player.state.playlist.medias.single.start,
      const Duration(milliseconds: 2400),
    );
    expect(f.errors, isEmpty);
  });

  test(
    'natural completion fires once for native queue entries and crossfades',
    () async {
      final f = await _Fixture.create(partMs: 600);
      final songs = [
        for (var i = 0; i < 2; i++)
          Song('l:whole-$i', 'Whole $i', path: f.songs.first.path, ms: 1800),
      ];
      for (final song in songs) {
        await f.db.saveTrack(song);
      }
      await f.deck.init({});
      await f.deck.replace(songs);
      await _until(() => f.completed.length == 2 && !f.deck.playing);
      expect(f.completed, songs.map((song) => song.key).toList());
      await f.deck.setCrossfade(1);
      f.completed.clear();
      await f.deck.replace(songs);
      await _until(() => f.completed.length == 2 && !f.deck.playing);
      expect(f.completed, songs.map((song) => song.key).toList());
      expect(f.decoders, hasLength(2));
      expect(f.errors, isEmpty);
    },
  );

  test('very short CUE parts complete and count once even before a position sample', () async {
    final f = await _Fixture.create(partMs: 30);
    await f.deck.init({});
    await f.deck.setRate(3);
    await f.deck.replace(f.songs);
    await _until(
      () =>
          f.deck.index == 2 && f.deck.player.state.completed && !f.deck.playing,
    );
    expect(f.resolved, [f.songs.first.key]);
    expect(f.completed, f.songs.map((song) => song.key).toList());
    expect(f.deck.counts, {for (final song in f.songs) song.key: 1});
    expect(f.errors, isEmpty);
  });

  test('appending adjacent parts extends the running decoder through the last part', () async {
    final f = await _Fixture.create(partMs: 1800);
    await f.deck.init({});
    await f.deck.replace([f.songs.first]);
    await _until(() => f.deck.position.value.inMilliseconds >= 150);
    await f.deck.enqueueAll([f.songs[1]], next: true);
    await _until(
      () => f.deck.index == 1 && f.deck.position.value.inMilliseconds > 150,
    );
    expect(f.resolved, [f.songs.first.key]);
    await f.deck.enqueueAll([f.songs.last]);
    await _until(
      () => f.deck.index == 2 && f.deck.position.value.inMilliseconds > 150,
    );
    await _until(() => f.deck.player.state.completed && !f.deck.playing);
    expect(f.resolved, [f.songs.first.key]);
    expect(f.decoders, hasLength(1));
    expect(f.completed, f.songs.map((s) => s.key).toList());
    expect(f.errors, isEmpty);
  });

  test('editing a CUE queue and changing modes rebuild only valid contiguous ranges', () async {
    final f = await _Fixture.create(partMs: 2400);
    await f.deck.init({});
    await f.deck.replace(f.songs);
    await f.deck.pause();
    await f.deck.edit((queue) => queue.removeAt(1));
    expect(
      f.deck.player.state.playlist.medias.single.end,
      const Duration(milliseconds: 2400),
    );
    await f.deck.enqueueAll([f.songs[1]], next: true);
    expect(f.deck.tracks, f.songs);
    expect(f.deck.player.state.playlist.medias.single.end, isNull);
    await f.deck.edit((queue) => queue.removeAt(0));
    expect(f.deck.current?.key, f.songs[1].key);
    expect(
      f.deck.player.state.playlist.medias.single.start,
      const Duration(milliseconds: 2400),
    );
    await f.deck.setMode(Mode.shuffle);
    expect(
      f.deck.player.state.playlist.medias.single.end,
      const Duration(milliseconds: 4800),
    );
    await f.deck.setMode(Mode.normal);
    expect(f.deck.player.state.playlist.medias.single.end, isNull);
    await f.deck.scheduleSleep(endOfTrack: true, fade: 0);
    expect(
      f.deck.player.state.playlist.medias.single.end,
      const Duration(milliseconds: 4800),
    );
    expect(f.deck.playing, isFalse);
    expect(f.completed, isEmpty);
    expect(f.errors, isEmpty);
  });

  test(
    'a mode change during resolution cancels the old merged range',
    () async {
      final f = await _Fixture.create();
      final entered = Completer<void>(), release = Completer<void>();
      var first = true;
      f.beforeResolve = (_) async {
        if (!first) return;
        first = false;
        entered.complete();
        await release.future;
      };
      await f.deck.init({});
      final replacing = f.deck.replace(f.songs);
      await entered.future.timeout(const Duration(seconds: 5));
      expect(f.deck.opening, isTrue);
      await f.deck.setMode(Mode.one);
      expect(f.deck.current?.key, f.songs.first.key);
      expect(
        f.deck.player.state.playlist.medias.single.end,
        const Duration(milliseconds: 1200),
      );
      expect(f.deck.playing, isTrue);
      release.complete();
      await replacing;
      expect(f.deck.mode, Mode.one);
      expect(
        f.deck.player.state.playlist.medias.single.end,
        const Duration(milliseconds: 1200),
      );
      expect(f.completed, isEmpty);
      expect(f.errors, isEmpty);
    },
  );
}

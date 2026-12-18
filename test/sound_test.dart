import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:omnimusic/core/db/store.dart';
import 'package:omnimusic/core/player/deck.dart';
import 'package:omnimusic/core/player/equalizer.dart';

/// Speed, equalizer and crossfade against the real decoder. Runs on the host
/// with a libmpv, or on a device with `flutter run test/sound_test.dart`.
void main() {
  const lib = String.fromEnvironment('MPV_LIBRARY');
  const folder = String.fromEnvironment('AUDIO_FIXTURES');
  if (lib.isEmpty || folder.isEmpty) return;
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const sampleRate = 48000;

  Future<void> set(Player player, String name, String value) =>
      (player.platform as dynamic).setProperty(name, value) as Future<void>;

  Future<Deck> start(List<String> errors) async {
    MediaKit.ensureInitialized(libmpv: lib);
    final db = Store.memory();
    final deck = Deck(db, localFile, errors.add)
      ..onCreate = (player) async => set(player, 'ao', 'null');
    addTearDown(() async {
      await deck.close();
      await db.close();
    });
    return deck;
  }

  Song song(Deck deck, String id, String file, int ms, [Json? meta]) => Song(
    'l:$id',
    id,
    path: '$folder/$file',
    ms: ms,
    album: meta == null ? '' : 'Album',
    meta: meta ?? {},
  );

  Future<void> until(bool Function() done, [int seconds = 10]) async {
    final clock = Stopwatch()..start();
    while (!done()) {
      if (clock.elapsed.inSeconds >= seconds) fail('Timed out');
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
  }

  /// Writes mono 16 bit samples.
  Future<File> writeWave(String path, List<int> samples) {
    final data = ByteData(44 + samples.length * 2);
    for (final (i, word) in [
      (0, 0x46464952),
      (4, data.lengthInBytes - 8),
      (8, 0x45564157),
      (12, 0x20746d66),
      (16, 16),
      (20, 0x10001),
      (24, sampleRate),
      (28, sampleRate * 2),
      (32, 0x100002),
      (36, 0x61746164),
      (40, data.lengthInBytes - 44),
    ]) {
      data.setUint32(i, word, Endian.little);
    }
    for (final (i, v) in samples.indexed) {
      data.setInt16(44 + i * 2, v, Endian.little);
    }
    return File(path).writeAsBytes(data.buffer.asUint8List());
  }

  /// Sends what a decoder plays to [out] instead of the speaker.
  void capture(Deck deck, File out) {
    deck.onCreate = (player) async {
      await set(player, 'ao', 'pcm');
      await set(player, 'ao-pcm-file', out.path);
      await set(player, 'ao-pcm-waveheader', 'no');
      await set(player, 'audio-format', 's16');
      await set(player, 'audio-samplerate', '$sampleRate');
      await set(player, 'audio-channels', 'mono');
    };
  }

  /// Plays a two second tone and returns its level and length as heard.
  Future<({double db, double seconds, int peak})> render(
    Directory dir,
    int hertz,
    Future<void> Function(Deck) setup,
  ) async {
    final errors = <String>[];
    final wave = await writeWave('${dir.path}/tone.wav', [
      for (int i = 0; i < sampleRate * 2; i++)
        (.5 * sin(2 * pi * hertz * i / sampleRate) * 32767).round(),
    ]);
    final out = File('${dir.path}/out.pcm');
    if (await out.exists()) await out.delete();
    final deck = await start(errors);
    capture(deck, out);
    final item = Song('l:tone', 'tone', path: wave.path, ms: 2000);
    await deck.db.saveTrack(item);
    await deck.init({});
    await deck.setVolume(100);
    await setup(deck);
    await deck.replace([item]);
    await until(() => deck.player.state.completed);
    await deck.stop();
    expect(errors, isEmpty);
    final pcm = (await out.readAsBytes()).buffer.asInt16List();
    final middle = pcm.sublist(pcm.length ~/ 4, pcm.length * 3 ~/ 4);
    final power = middle.fold(0.0, (a, v) => a + v * v) / middle.length;
    return (
      db: 10 * log(power) / ln10,
      seconds: pcm.length / sampleRate,
      peak: pcm.fold(0, (a, v) => max(a, v.abs())),
    );
  }

  test('the heard level follows gain, equalizer and speed', () async {
    final dir = await Directory.systemTemp.createTemp('omni-sound-');
    addTearDown(() => dir.delete(recursive: true));
    final plain = await render(dir, 1000, (_) async {});
    expect(plain.seconds, closeTo(2, .05));

    final gained = await render(dir, 1000, (deck) async {
      deck.gains['l:tone'] = -6;
    });
    expect(gained.db - plain.db, closeTo(-6, .3));

    final fast = await render(dir, 1000, (deck) => deck.setRate(2));
    expect(fast.seconds, closeTo(1, .1));
    expect(fast.db - plain.db, closeTo(0, 1));

    for (final hertz in [62, 1000, 8000]) {
      final flat = await render(dir, hertz, (_) async {});
      for (final name in ['bass', 'rock']) {
        final eq = Equalizer(on: true, gains: Equalizer.presets[name]!);
        final shaped = await render(dir, hertz, (d) => d.setEqualizer(eq));
        final expected = eq.responseAt(hertz.toDouble()) + eq.headroom;
        expect(
          shaped.db - flat.db,
          closeTo(expected, .4),
          reason: '$name $hertz Hz',
        );
        expect(shaped.peak, lessThan(32767));
      }
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('album tracks keep every sample while crossfade is on', () async {
    final dir = await Directory.systemTemp.createTemp('omni-sound-');
    addTearDown(() => dir.delete(recursive: true));
    const split = 48173, frames = split + 50309;
    final samples = [
      for (int n = 0; n < frames; n++)
        (16000 * sin(2 * pi * 431 * n / sampleRate)).round(),
    ];
    final files = [
      await writeWave('${dir.path}/1.wav', samples.sublist(0, split)),
      await writeWave('${dir.path}/2.wav', samples.sublist(split)),
    ];
    for (final shaped in [false, true]) {
      final errors = <String>[], out = File('${dir.path}/$shaped.pcm');
      final deck = await start(errors);
      capture(deck, out);
      final album = [
        for (final (i, file) in files.indexed)
          Song(
            'l:$i',
            '$i',
            path: file.path,
            ms: 1000,
            album: 'Album',
            meta: {'track': i + 1},
          ),
      ];
      for (final s in album) {
        await deck.db.saveTrack(s);
      }
      await deck.init({});
      await deck.setVolume(100);
      await deck.setCrossfade(4);
      if (shaped) {
        await deck.setEqualizer(
          Equalizer(on: true, gains: Equalizer.presets['rock']!),
        );
      }
      await deck.replace(album);
      await until(() => deck.index == 1 && deck.player.state.completed);
      await deck.stop();
      final heard = (await out.readAsBytes()).buffer.asInt16List();
      if (shaped) {
        // The filter neither drops nor repeats samples between tracks.
        expect(heard.length, closeTo(frames, 8));
      } else {
        expect(heard, samples);
      }
      expect(errors, isEmpty);
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('local songs overlap and leave one decoder playing', () async {
    final errors = <String>[];
    final deck = await start(errors);
    final songs = [
      song(deck, 'a', 'second.mp3', 4000),
      song(deck, 'b', 'second.mp3', 4000),
      song(deck, 'c', 'second.mp3', 4000),
    ];
    for (final s in songs) {
      await deck.db.saveTrack(s);
    }
    await deck.init({});
    await deck.setCrossfade(2);
    await deck.replace(songs);
    final first = deck.player, version = deck.actionVersion;
    await until(() => deck.index == 1 && deck.playing);
    expect(identical(deck.player, first), isFalse);
    // Both are heard, and the old song has not been cut.
    expect(first.state.playing, isTrue);
    expect(first.state.completed, isFalse);
    expect(deck.actionVersion, version);
    expect(deck.effectiveVolume, lessThan(60));
    final overlap = Stopwatch()..start();
    await until(() => !first.state.playing);
    expect(overlap.elapsedMilliseconds, inInclusiveRange(700, 1700));
    // The old song may end a moment before the last volume step.
    await until(() => deck.effectiveVolume == 85, 1);
    expect(deck.playing, isTrue);
    expect(deck.counts, {'l:a': 1, 'l:b': 1});
    // Pausing during the next crossfade silences both songs.
    await until(() => deck.index == 2 && deck.playing);
    expect(identical(deck.player, first), isTrue);
    await deck.pause();
    expect(deck.playing, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final held = deck.position.value;
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(deck.position.value, held);
    expect(deck.index, 2);
    await deck.play();
    await until(() => deck.position.value > held);
    expect(deck.effectiveVolume, 85);
    expect(errors, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('skipping during a crossfade plays only the chosen song', () async {
    final errors = <String>[];
    final deck = await start(errors);
    final songs = [
      for (final id in ['a', 'b', 'c']) song(deck, id, 'second.mp3', 4000),
    ];
    for (final s in songs) {
      await deck.db.saveTrack(s);
    }
    await deck.init({});
    await deck.setCrossfade(2);
    await deck.replace(songs);
    final first = deck.player;
    await until(() => deck.index == 1 && deck.playing);
    await deck.skipToNext();
    expect(deck.index, 2);
    expect(first.state.playing, isFalse);
    await until(() => deck.position.value > Duration.zero);
    expect(deck.effectiveVolume, 85);
    // The queue ends without starting over.
    await until(() => !deck.playing);
    expect(deck.index, 2);
    expect(errors, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('album order, one-song repeat and sleep do not crossfade', () async {
    final errors = <String>[];
    final deck = await start(errors);
    final album = [
      for (int i = 1; i <= 3; i++)
        song(deck, 't$i', i == 1 ? 'first.flac' : 'second.mp3', 1500, {
          'track': i == 3 ? 7 : i,
        }),
    ];
    for (final s in album) {
      await deck.db.saveTrack(s);
    }
    await deck.init({});
    await deck.setCrossfade(2);
    await deck.replace(album);
    final first = deck.player;
    // Tracks 1 and 2 belong together, track 7 does not.
    expect(first.state.playlist.medias, hasLength(2));
    await until(() => deck.index == 1);
    expect(identical(deck.player, first), isTrue);
    await until(() => deck.index == 2 && deck.playing);
    expect(identical(deck.player, first), isFalse);

    await deck.setMode(Mode.one);
    await deck.select(0);
    final single = deck.player;
    await until(() => deck.counts['l:t1'] == 3);
    expect(identical(deck.player, single), isTrue);

    await deck.setMode(Mode.normal);
    await deck.scheduleSleep(endOfTrack: true, fade: 0);
    await deck.select(0);
    await until(() => !deck.playing && !deck.opening && !deck.stopAfterTrack);
    expect(deck.index, 0);
    expect(errors, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('albums shuffle as wholes and long recordings resume', () async {
    final errors = <String>[];
    final deck = await start(errors);
    Song track(String album, int number) => Song(
      'l:$album$number',
      '$album$number',
      album: album,
      path: '$folder/second.mp3',
      ms: 4000,
      meta: {'track': number},
    );
    final songs = [
      for (final album in ['A', 'B', 'C'])
        for (final n in [3, 1, 2]) track(album, n),
    ];
    for (final s in songs) {
      await deck.db.saveTrack(s);
    }
    await deck.init({});
    await deck.setMode(Mode.shuffle);
    await deck.shuffleAlbums(songs);
    expect(deck.mode, Mode.normal);
    final titles = deck.tracks.map((s) => s.title).toList();
    for (int i = 0; i < 9; i += 3) {
      final album = titles[i][0];
      expect(titles.sublist(i, i + 3), ['${album}1', '${album}2', '${album}3']);
    }
    expect(titles.map((t) => t[0]).toSet(), hasLength(3));
    final book = Song('l:book', 'book', ms: 3600000, path: '$folder/x.m4b');
    deck.resume['l:book'] = 600000;
    expect(deck.resumeAt(book), const Duration(milliseconds: 595000));
    expect(deck.resumeAt(songs.first), Duration.zero);
    deck.resume['l:A1'] = 2000;
    expect(deck.resumeAt(songs[1]), Duration.zero);
    expect(errors, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a part of an album file plays only its own range', () async {
    final errors = <String>[];
    final deck = await start(errors);
    final parts = [
      for (final (i, from) in [0, 1500].indexed)
        Song(
          'l:part$i',
          'part$i',
          path: '$folder/second.mp3',
          ms: i == 0 ? 1500 : 2000,
          meta: {'cueStart': from, if (i == 0) 'cueEnd': 1500, 'track': i + 1},
        ),
    ];
    for (final s in parts) {
      await deck.db.saveTrack(s);
    }
    await deck.init({});
    await deck.replace(parts, 1);
    await until(() => deck.position.value > const Duration(milliseconds: 200));
    expect(deck.length.value, const Duration(milliseconds: 2000));
    expect(deck.position.value, lessThan(const Duration(milliseconds: 1200)));
    await deck.seek(const Duration(milliseconds: 1000));
    await until(() => deck.position.value > const Duration(milliseconds: 1100));
    expect(deck.position.value, lessThan(const Duration(milliseconds: 1800)));
    await deck.select(0);
    await until(() => deck.position.value > const Duration(milliseconds: 300));
    // The first part stops at its end and moves on to the second.
    await until(() => deck.index == 1, 6);
    await until(() => deck.position.value > Duration.zero);
    expect(deck.position.value, lessThan(const Duration(milliseconds: 1000)));
    expect(errors, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a repeated part plays again and keeps one play count', () async {
    final errors = <String>[];
    final deck = await start(errors);
    final songs = [
      song(deck, 'a', 'second.mp3', 4000),
      song(deck, 'b', 'second.mp3', 4000),
    ];
    for (final s in songs) {
      await deck.db.saveTrack(s);
    }
    await deck.init({});
    await deck.setCrossfade(2);
    await deck.replace(songs);
    await until(() => deck.position.value > Duration.zero);
    await deck.setLoop(
      const Duration(milliseconds: 1000),
      const Duration(milliseconds: 2000),
    );
    var wraps = 0, last = deck.position.value;
    final clock = Stopwatch()..start();
    while (clock.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final now = deck.position.value;
      if (now < last - const Duration(milliseconds: 400)) wraps++;
      last = now;
      expect(now, lessThan(const Duration(milliseconds: 2400)));
    }
    expect(wraps, greaterThanOrEqualTo(3));
    expect(deck.index, 0);
    expect(deck.counts['l:a'], 1);
    // The end is kept away from the last frame.
    await deck.setLoop(
      const Duration(milliseconds: 3000),
      const Duration(milliseconds: 9000),
    );
    expect(
      deck.loop!.to,
      deck.length.value - const Duration(milliseconds: 300),
    );
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(deck.index, 0);
    deck.clearLoop();
    await until(() => deck.index == 1);
    expect(errors, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('speed and crossfade survive a restart', () async {
    final errors = <String>[];
    final deck = await start(errors);
    await deck.init({});
    await deck.setRate(1.5);
    final again = Deck(deck.db, localFile, errors.add);
    addTearDown(again.close);
    await again.init({});
    expect(again.rate, 1.5);
    expect(again.player.state.rate, 1.5);
    await again.setRate(99);
    expect(again.rate, 3);
    expect(errors, isEmpty);
  });
}
